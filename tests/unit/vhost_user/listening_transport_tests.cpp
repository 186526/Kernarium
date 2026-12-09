// SPDX-License-Identifier: GPL-2.0-or-later

/* The listening transport is the object a front end reaches: it binds a
 * filesystem socket and serves every accepted connection with a server built
 * from a device the transport creates for that connection, until the caller
 * requests a stop. The cases that connect a plain client to that socket take
 * their protocol helpers from the GPU test support. */

#include "gpu_test_support.hpp"
#include "scratch_directory.hpp"
#include "vhost_user_listening_transport.hpp"

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <filesystem>
#include <functional>
#include <future>
#include <memory>
#include <poll.h>
#include <span>
#include <string>
#include <string_view>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {

using namespace uml::gpu::testing;
using namespace std::chrono_literals;
using uml::gpu::ListeningTransportOptions;
using uml::gpu::VhostUserListeningTransport;
using uml::testing::require;
using uml::virtio::VhostUserQueueAction;
using uml::virtio::VhostUserQueueResult;

/* A device that answers every request with two bytes, so a reply shows that
 * the connection is served by a device the transport built for it. */
class TagDevice final : public FixtureDevice {
public:
    TagDevice() : FixtureDevice("tag", 1) {}

    VhostUserQueueResult processQueue(
        std::uint32_t,
        std::uint64_t,
        std::span<const std::uint8_t>,
        std::size_t) override
    {
        return {VhostUserQueueAction::complete, {0x5a, 0x5b}};
    }
};

/* Connects to the socket at `path`, or returns -1 while nothing listens
 * there. */
[[nodiscard]] int connectTo(const std::filesystem::path& path)
{
    sockaddr_un address {};
    address.sun_family = AF_UNIX;
    const std::string rawPath = path.string();
    require(rawPath.size() < sizeof(address.sun_path));
    std::memcpy(address.sun_path, rawPath.c_str(), rawPath.size() + 1U);
    const int connection = ::socket(AF_UNIX, SOCK_STREAM, 0);
    require(connection >= 0);
    if (::connect(connection,
            reinterpret_cast<const sockaddr*>(&address),
            sizeof(address)) != 0) {
        ::close(connection);
        return -1;
    }
    return connection;
}

void requireSocketPathRemoved(const std::filesystem::path& path)
{
    struct stat info {};
    require(::lstat(path.c_str(), &info) != 0 && errno == ENOENT,
        "the transport left its socket path behind");
}

/* Ends the case without unwinding: a thread it started reads the case's frame,
 * so once a bound passes the frame cannot be unwound from under it. */
[[noreturn]] void endCase(std::string_view what)
{
    std::fwrite(what.data(), 1, what.size(), stderr);
    std::fputc('\n', stderr);
    std::_Exit(1);
}

/* Waits `limit` for the thread serving `transport` to return, and ends the
 * case instead of hanging when the listener never observes the stop. */
void joinWithin(std::thread& serving,
    std::future<void>& finished,
    std::chrono::milliseconds limit,
    std::string_view what)
{
    if (finished.wait_for(limit) != std::future_status::ready)
        endCase(what);
    serving.join();
}

/* Waits at most `limit` for `descriptor` to become readable, and ends the case
 * when it does not. */
void requireReadableWithin(int descriptor,
    std::chrono::milliseconds limit,
    std::string_view what)
{
    const auto deadline = std::chrono::steady_clock::now() + limit;
    pollfd waiting {.fd = descriptor, .events = POLLIN, .revents = 0};
    for (;;) {
        const auto remaining =
            std::chrono::duration_cast<std::chrono::milliseconds>(
            deadline - std::chrono::steady_clock::now());
        if (remaining <= 0ms)
            endCase(what);
        const int ready =
            ::poll(&waiting, 1, static_cast<int>(remaining.count()));
        if (ready > 0)
            return;
        if (ready < 0 && errno != EINTR)
            endCase(what);
    }
}

/* Reads `size` bytes before `deadline`, ending the case when they do not
 * arrive. */
void readExactWithin(int descriptor,
    void* destination,
    std::size_t size,
    std::chrono::steady_clock::time_point deadline,
    std::string_view what)
{
    auto* bytes = static_cast<std::uint8_t*>(destination);
    while (size != 0) {
        const auto remaining =
            std::chrono::duration_cast<std::chrono::milliseconds>(
            deadline - std::chrono::steady_clock::now());
        requireReadableWithin(descriptor, remaining, what);
        const auto count = ::read(descriptor, bytes, size);
        if (count <= 0)
            endCase(what);
        bytes += count;
        size -= static_cast<std::size_t>(count);
    }
}

/* Reads the feature reply before `limit`, so a server that never answers ends
 * the case instead of leaving the process blocked in a read. */
[[nodiscard]] std::uint64_t getFeaturesWithin(int connection,
    std::chrono::milliseconds limit,
    std::string_view what)
{
    sendRequest(connection, uml::gpu::protocol::VhostRequest::getFeatures, {}, {},
        false);
    const auto deadline = std::chrono::steady_clock::now() + limit;
    uml::gpu::protocol::VhostHeader header {};
    std::uint64_t features = 0;
    readExactWithin(connection, &header, sizeof(header), deadline, what);
    readExactWithin(connection, &features, sizeof(features), deadline, what);
    require(header.request == static_cast<std::uint32_t>(
                                 uml::gpu::protocol::VhostRequest::getFeatures));
    require(header.flags ==
        (uml::gpu::protocol::vhostUserVersion |
            uml::gpu::protocol::vhostUserReply));
    require(header.size == sizeof(features));
    return features;
}

void servesOneAcceptedConnection()
{
    const uml::testing::ScratchSubdirectory directory {
        "vhost-user-listening-XXXXXX", uml::testing::socket_scratch_parent()};
    const std::filesystem::path socketPath = directory.path() / "transport.sock";

    const ListeningTransportOptions options {
        .socketPath = socketPath,
        .transportDescription = "test filesystem socket"};
    std::atomic<int> devicesCreated {};
    VhostUserListeningTransport transport {options, [&devicesCreated] {
        devicesCreated.fetch_add(1, std::memory_order_relaxed);
        return std::make_unique<TagDevice>();
    }};

    std::atomic_bool stop {};
    std::atomic_bool failed {};
    std::exception_ptr failure;
    auto finished = std::make_shared<std::promise<void>>();
    std::future<void> done = finished->get_future();
    std::thread serving {[&, finished] {
        try {
            transport.run(stop);
        } catch (...) {
            failure = std::current_exception();
            failed.store(true, std::memory_order_release);
        }
        finished->set_value();
    }};

    int connection = -1;
    const auto deadline = std::chrono::steady_clock::now() + 5s;
    while (connection < 0) {
        if (failed.load(std::memory_order_acquire)) {
            serving.join();
            std::rethrow_exception(failure);
        }
        require(std::chrono::steady_clock::now() < deadline,
            "the listening transport never accepted a connection");
        connection = connectTo(socketPath);
        if (connection < 0)
            std::this_thread::sleep_for(10ms);
    }

    /* Read the reply while the server still serves the connection; it carries
     * the transport's feature set, so it shows this device answered. */
    const std::uint64_t features = getFeaturesWithin(connection, 5000ms,
        "the served connection never answered the feature request");

    stop = true;
    joinWithin(serving, done, 2000ms, "the listening transport did not stop");
    if (failure)
        std::rethrow_exception(failure);

    require(devicesCreated.load() == 1,
        "the transport did not build one device for the connection");
    waitForConnectionClose(connection);
    ::close(connection);
    requireSocketPathRemoved(socketPath);
    require(features == (uml::gpu::protocol::vhostFeatureProtocol |
                            uml::gpu::protocol::virtioFeatureVersion1 |
                            uml::virtio::VhostUserDevice::queueFeatures()),
        "the accepted connection was not served by the transport's device");
}

void stopEndsTheListener()
{
    const uml::testing::ScratchSubdirectory directory {
        "vhost-user-listening-stop-XXXXXX",
        uml::testing::socket_scratch_parent()};
    const std::filesystem::path socketPath = directory.path() / "transport.sock";

    const ListeningTransportOptions options {
        .socketPath = socketPath,
        .transportDescription = "test filesystem socket"};
    std::atomic<int> devicesCreated {};
    VhostUserListeningTransport transport {options, [&devicesCreated] {
        devicesCreated.fetch_add(1, std::memory_order_relaxed);
        return std::make_unique<TagDevice>();
    }};

    std::atomic_bool stop {};
    std::atomic_bool failed {};
    std::atomic_bool servingConnection {};
    std::exception_ptr failure;
    auto finished = std::make_shared<std::promise<void>>();
    std::future<void> done = finished->get_future();
    std::thread serving {[&, finished] {
        try {
            transport.run(stop, [&servingConnection] {
                servingConnection.store(true, std::memory_order_release);
            });
        } catch (...) {
            failure = std::current_exception();
            failed.store(true, std::memory_order_release);
        }
        finished->set_value();
    }};

    /* Serve one connection for real, then stop: the listener only ends after
     * the stop, not before its first poll. */
    const auto deadline = std::chrono::steady_clock::now() + 5s;
    const auto requireListening = [&] {
        if (failed.load(std::memory_order_acquire)) {
            serving.join();
            std::rethrow_exception(failure);
        }
        require(std::chrono::steady_clock::now() < deadline,
            "the listening transport never served a connection");
    };
    int connection = -1;
    while (connection < 0) {
        requireListening();
        connection = connectTo(socketPath);
        if (connection < 0)
            std::this_thread::sleep_for(10ms);
    }
    while (!servingConnection.load(std::memory_order_acquire)) {
        requireListening();
        std::this_thread::sleep_for(1ms);
    }

    ::close(connection);
    stop = true;
    joinWithin(serving, done, 2000ms,
        "a stop did not end the listener within two seconds");
    if (failure)
        std::rethrow_exception(failure);
    require(devicesCreated.load() == 1,
        "the transport did not build one device for the served connection");
    requireSocketPathRemoved(socketPath);
}

void stopWithoutConnection()
{
    const uml::testing::ScratchSubdirectory directory {
        "vhost-user-listening-idle-XXXXXX",
        uml::testing::socket_scratch_parent()};
    const std::filesystem::path socketPath = directory.path() / "transport.sock";

    const ListeningTransportOptions options {
        .socketPath = socketPath,
        .transportDescription = "test filesystem socket"};
    std::atomic<int> devicesCreated {};
    VhostUserListeningTransport transport {options, [&devicesCreated] {
        devicesCreated.fetch_add(1, std::memory_order_relaxed);
        return std::make_unique<TagDevice>();
    }};

    std::atomic_bool stop {};
    std::atomic_bool failed {};
    std::exception_ptr failure;
    auto finished = std::make_shared<std::promise<void>>();
    std::future<void> done = finished->get_future();
    std::thread serving {[&, finished] {
        try {
            transport.run(stop);
        } catch (...) {
            failure = std::current_exception();
            failed.store(true, std::memory_order_release);
        }
        finished->set_value();
    }};

    /* bind() has returned; the loop re-reads the stop flag each iteration, so a
     * stop set here is seen within one 100 ms poll interval; no client connects. */
    const auto deadline = std::chrono::steady_clock::now() + 5s;
    for (;;) {
        if (failed.load(std::memory_order_acquire)) {
            serving.join();
            std::rethrow_exception(failure);
        }
        struct stat info {};
        if (::lstat(socketPath.c_str(), &info) == 0)
            break;
        require(errno == ENOENT,
            "the transport socket path could not be inspected");
        require(std::chrono::steady_clock::now() < deadline,
            "the listening transport never bound its socket path");
        std::this_thread::sleep_for(10ms);
    }

    stop = true;
    joinWithin(serving, done, 2000ms,
        "a stop without a connection did not end the listener");
    if (failure)
        std::rethrow_exception(failure);

    require(devicesCreated.load() == 0,
        "the transport built a device with no connection");
    requireSocketPathRemoved(socketPath);
}

} // namespace

/* With a case's name as its argument, runs that case alone. */
int main(int argc, char** argv)
{
    struct Case {
        const char* name;
        std::function<void()> run;
    };
    const std::vector<Case> cases {
        {"single-connection", servesOneAcceptedConnection},
        {"stop", stopEndsTheListener},
        {"stop-without-connection", stopWithoutConnection},
    };
    try {
        for (const auto& test : cases) {
            if (argc > 1 && std::string {argv[1]} != test.name)
                continue;
            test.run();
        }
    } catch (const std::exception& error) {
        std::fprintf(stderr, "%s\n", error.what());
        return 1;
    }
    std::puts("vhost-user listening transport ok");
    return 0;
}
