// SPDX-License-Identifier: GPL-2.0-or-later
/* The launcher of the HVF monitor process.
 *
 * The monitor takes one Unix socket per device and serves the device over it,
 * so the sockets must exist before the monitor starts and must outlive it.
 * This launcher listens on each socket, starts the monitor with their paths,
 * and stops the monitor and joins its listeners before the sockets close. A
 * device socket is an absolute path the caller chose; this process removes
 * the node it bound. */

#include "endpoint.hpp"
#include "host_battery.hpp"
#include "vhost_user_device.hpp"
#include "vhost_user_listening_transport.hpp"
#include "virtio_battery_device.hpp"
#include "virtio_vsock_device.hpp"

#include <atomic>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <filesystem>
#include <memory>
#include <mutex>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <thread>
#include <utility>
#include <vector>

#include <crt_externs.h>
#include <signal.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

namespace {

constexpr std::string_view usage_text =
	"usage: uml-hvf-launcher --kernel <path> [--vmm <path>] [--fdt <path>]\n"
	"                        [--ram-mib <mib>] [--vcpus <count>]\n"
	"                        [--device <name>=<socket>]...\n"
	"                        [--stop-timeout-ms <millis>]\n"
	"\n"
	"The VMM executable is --vmm or $UML_VMM_CLI. A device is `battery` or\n"
	"`vsock`, and its socket path must be absolute and must not exist.\n";

/* How long a device socket may take to appear, and how often to look. The
 * transport binds before it serves, but reports nothing until an accepted
 * connection, so this process waits for the node itself. */
constexpr int bindWaitMilliseconds = 5000;
constexpr int bindPollMilliseconds = 100;

/* How often the monitor is reaped while it runs. */
constexpr int reapPollMilliseconds = 50;

enum class DeviceKind { battery, vsock };

struct DeviceRequest final {
	DeviceKind kind {DeviceKind::battery};
	std::string name;
	std::filesystem::path socketPath;
};

struct Options final {
	std::filesystem::path vmm_path;
	std::filesystem::path kernel_path;
	std::optional<std::filesystem::path> fdt_path;
	unsigned ram_mib {2048};
	unsigned vcpu_count {1};
	unsigned stop_timeout_ms {5000};
	std::vector<DeviceRequest> devices;
};

volatile sig_atomic_t pending_signal {};

void note_termination(int signal_number)
{
	pending_signal = signal_number;
}

void install_signal_handlers()
{
	/* The launcher decides when the sockets close, so it must unwind rather
	 * than take the socket path signal cleanup, which ends the process
	 * without stopping the monitor. */
	struct sigaction action {};
	action.sa_handler = note_termination;
	sigemptyset(&action.sa_mask);
	for (const int signal_number : {SIGTERM, SIGINT, SIGHUP}) {
		if (::sigaction(signal_number, &action, nullptr) < 0) {
			std::perror("hvf-launcher: sigaction");
			std::exit(1);
		}
	}
}

template <typename Number>
Number parse_number(std::string_view name, std::string_view text)
{
	Number value {};
	const auto outcome = std::from_chars(
		text.data(), text.data() + text.size(), value);
	if (text.empty() || outcome.ec != std::errc {} ||
	    outcome.ptr != text.data() + text.size())
		throw std::invalid_argument {
			std::string {name} + " expects a number, not " +
			std::string {text}};
	return value;
}

std::string_view take_value(
	int argc, char *const argv[], int &index, std::string_view name)
{
	if (index + 1 >= argc)
		throw std::invalid_argument {
			std::string {name} + " requires a value"};
	return argv[++index];
}

DeviceRequest parse_device(std::string_view text)
{
	const auto separator = text.find('=');
	if (separator == std::string_view::npos || separator == 0 ||
	    separator + 1 == text.size())
		throw std::invalid_argument {
			"--device is written <name>=<socket>, not " +
			std::string {text}};
	const std::string name {text.substr(0, separator)};
	const std::filesystem::path path {
		std::string {text.substr(separator + 1)}};
	if (!path.is_absolute())
		throw std::invalid_argument {
			"device " + name + " socket path " + path.string() +
			" is not absolute"};
	DeviceKind kind {};
	if (name == "battery")
		kind = DeviceKind::battery;
	else if (name == "vsock")
		kind = DeviceKind::vsock;
	else
		throw std::invalid_argument {"unknown device " + name};
	return DeviceRequest {.kind = kind, .name = name, .socketPath = path};
}

Options parse_arguments(int argc, char *const argv[])
{
	Options options;
	for (int index = 1; index < argc; ++index) {
		const std::string_view argument {argv[index]};
		if (argument == "--vmm") {
			options.vmm_path =
				std::string {take_value(argc, argv, index, "--vmm")};
		} else if (argument == "--kernel") {
			options.kernel_path = std::string {
				take_value(argc, argv, index, "--kernel")};
		} else if (argument == "--fdt") {
			options.fdt_path = std::filesystem::path {std::string {
				take_value(argc, argv, index, "--fdt")}};
		} else if (argument == "--ram-mib") {
			options.ram_mib = parse_number<unsigned>(
				"--ram-mib",
				take_value(argc, argv, index, "--ram-mib"));
		} else if (argument == "--vcpus") {
			options.vcpu_count = parse_number<unsigned>(
				"--vcpus",
				take_value(argc, argv, index, "--vcpus"));
		} else if (argument == "--stop-timeout-ms") {
			options.stop_timeout_ms = parse_number<unsigned>(
				"--stop-timeout-ms",
				take_value(argc, argv, index, "--stop-timeout-ms"));
		} else if (argument == "--device") {
			DeviceRequest request = parse_device(
				take_value(argc, argv, index, "--device"));
			for (const DeviceRequest &existing : options.devices)
				if (existing.name == request.name)
					throw std::invalid_argument {
						"device " + request.name +
						" is given more than once"};
			options.devices.push_back(std::move(request));
		} else {
			throw std::invalid_argument {
				"unknown option " + std::string {argument}};
		}
	}
	if (options.vmm_path.empty()) {
		const char *environment = std::getenv("UML_VMM_CLI");
		if (environment != nullptr && *environment != '\0')
			options.vmm_path = environment;
		else
			throw std::invalid_argument {
				"no VMM executable; give --vmm <path> or set "
				"UML_VMM_CLI"};
	}
	if (options.kernel_path.empty())
		throw std::invalid_argument {"--kernel is required"};
	return options;
}

std::unique_ptr<uml::virtio::VhostUserDevice> make_device(
	const DeviceRequest &request)
{
	switch (request.kind) {
	case DeviceKind::battery:
		return std::make_unique<uml::battery::VirtioBatteryDevice>(
			uml::platform::makeAppleHostBatteryProvider());
	case DeviceKind::vsock:
		return std::make_unique<uml::vsock::VirtioVsockDevice>(
			std::make_shared<uml::vsock::Gateway>());
	}
	throw std::invalid_argument {"unknown device " + request.name};
}

bool node_is_socket(const std::filesystem::path &path)
{
	struct stat status {};
	return ::lstat(path.c_str(), &status) == 0 && S_ISSOCK(status.st_mode);
}

/* Waits until every device socket is bound, so the monitor never connects to a
 * node the launcher has not made yet. A transport that failed ends the wait
 * early, and its exception is reported instead of a timeout; a terminating
 * signal ends it too, so the monitor is never started for it. */
void wait_until_bound(
	const std::vector<DeviceRequest> &devices,
	const std::atomic_bool &failed)
{
	const auto deadline = std::chrono::steady_clock::now() +
		std::chrono::milliseconds {bindWaitMilliseconds};
	while (true) {
		if (failed.load() || pending_signal != 0)
			return;
		bool allBound = true;
		for (const DeviceRequest &device : devices)
			if (!node_is_socket(device.socketPath)) {
				allBound = false;
				break;
			}
		if (allBound)
			return;
		if (std::chrono::steady_clock::now() >= deadline)
			throw std::runtime_error {
				"device sockets were not bound within 5 s"};
		std::this_thread::sleep_for(
			std::chrono::milliseconds {bindPollMilliseconds});
	}
}

pid_t spawn_vmm(const Options &options)
{
	std::vector<std::string> arguments {
		options.vmm_path.string(),
		"--kernel",
		options.kernel_path.string(),
		"--ram-mib",
		std::to_string(options.ram_mib),
		"--vcpus",
		std::to_string(options.vcpu_count),
		"--stop-timeout-ms",
		std::to_string(options.stop_timeout_ms)};
	if (options.fdt_path)
		arguments.insert(
			arguments.end(),
			{"--fdt", options.fdt_path->string()});
	for (const DeviceRequest &device : options.devices)
		arguments.insert(
			arguments.end(),
			{"--device-socket", device.socketPath.string()});
	std::vector<char *> pointers;
	pointers.reserve(arguments.size() + 1);
	for (std::string &argument : arguments)
		pointers.push_back(argument.data());
	pointers.push_back(nullptr);

	pid_t child {};
	const int status = ::posix_spawn(
		&child,
		options.vmm_path.c_str(),
		nullptr,
		nullptr,
		pointers.data(),
		*_NSGetEnviron());
	if (status != 0)
		throw std::runtime_error {
			"cannot start the VMM " + options.vmm_path.string() + ": " +
			std::strerror(status)};
	return child;
}

/* Reaps the monitor, ending it with SIGTERM when the caller is asked to
 * terminate and with SIGKILL when its own stop timeout expires. Returns the
 * status the launcher reports for the monitor: the signal's number plus 128
 * when a signal ended it, otherwise its exit status. */
int wait_for_vmm(pid_t child, unsigned stop_timeout_ms)
{
	bool terminating = false;
	auto stopDeadline = std::chrono::steady_clock::time_point {};
	while (true) {
		int status {};
		const pid_t reaped = ::waitpid(child, &status, WNOHANG);
		if (reaped == child) {
			/* The caller's signal is what ended this process, so the
			 * launcher reports it however the monitor reacted. */
			if (terminating)
				return 128 + pending_signal;
			if (WIFSIGNALED(status))
				return 128 + WTERMSIG(status);
			return WEXITSTATUS(status);
		}
		if (reaped < 0 && errno != EINTR)
			throw std::runtime_error {
				"cannot reap the VMM: " +
				std::string {std::strerror(errno)}};

		const auto now = std::chrono::steady_clock::now();
		if (!terminating && pending_signal != 0) {
			terminating = true;
			stopDeadline = now +
				std::chrono::milliseconds {stop_timeout_ms};
			::kill(child, SIGTERM);
		} else if (terminating && now >= stopDeadline) {
			::kill(child, SIGKILL);
			int killed {};
			while (::waitpid(child, &killed, 0) < 0 && errno == EINTR) {
			}
			return 128 + SIGKILL;
		}
		std::this_thread::sleep_for(
			std::chrono::milliseconds {reapPollMilliseconds});
	}
}

int run(const Options &options)
{
	install_signal_handlers();

	std::atomic_bool stop {false};
	std::atomic_bool failed {false};
	std::mutex failure_mutex;
	std::exception_ptr failure;

	std::vector<std::unique_ptr<uml::gpu::VhostUserListeningTransport>>
		transports;
	std::vector<std::thread> threads;
	try {
		for (const DeviceRequest &request : options.devices)
			transports.push_back(
				std::make_unique<
					uml::gpu::VhostUserListeningTransport>(
					uml::gpu::ListeningTransportOptions {
						.socketPath = request.socketPath,
						.transportDescription =
							"Virtio " + request.name},
					[request] { return make_device(request); }));

		for (auto &transport : transports) {
			uml::gpu::VhostUserListeningTransport *served =
				transport.get();
			threads.emplace_back([served, &stop, &failed,
					      &failure_mutex, &failure] {
				try {
					served->run(stop);
				} catch (...) {
					/* Whichever transport fails first is
					 * the one reported; the others then
					 * see the stop flag. */
					std::lock_guard<std::mutex> lock {
						failure_mutex};
					if (!failure)
						failure = std::current_exception();
					failed.store(true);
				}
			});
		}

		wait_until_bound(options.devices, failed);

		int status {};
		if (failed.load()) {
			/* Nothing to start the monitor for. */
		} else if (pending_signal != 0) {
			/* Asked to end before the monitor started. */
			status = 128 + pending_signal;
		} else {
			const pid_t child = spawn_vmm(options);
			status = wait_for_vmm(child, options.stop_timeout_ms);
		}

		stop.store(true);
		for (std::thread &thread : threads)
			thread.join();
		threads.clear();
		transports.clear();

		std::lock_guard<std::mutex> lock {failure_mutex};
		if (failure)
			std::rethrow_exception(failure);
		return status;
	} catch (...) {
		/* Any exit path stops the devices the same way an ordinary end
		 * does, so no socket outlives this process. */
		stop.store(true);
		for (std::thread &thread : threads)
			if (thread.joinable())
				thread.join();
		transports.clear();
		throw;
	}
}

} // namespace

int main(int argc, char *argv[])
{
	if (argc == 2 &&
	    (std::string_view {argv[1]} == "--help" ||
	     std::string_view {argv[1]} == "-h")) {
		std::fputs(usage_text.data(), stdout);
		return 0;
	}
	try {
		return run(parse_arguments(argc, argv));
	} catch (const std::invalid_argument &error) {
		std::fprintf(stderr, "hvf-launcher: %s\n", error.what());
		std::fputs(usage_text.data(), stderr);
		return 2;
	} catch (const std::exception &error) {
		std::fprintf(stderr, "hvf-launcher: %s\n", error.what());
		return 1;
	}
}
