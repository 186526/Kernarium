// SPDX-License-Identifier: GPL-2.0-or-later

/* The listening transport is the object a front end reaches: it binds a
 * filesystem socket and serves every accepted connection with a server built
 * from a device the transport creates for that connection, until the caller
 * requests a stop. These cases connect a plain client to that socket, so the
 * protocol helpers they use come from the GPU test support. */

#include "gpu_test_support.hpp"
#include "scratch_directory.hpp"
#include "vhost_user_listening_transport.hpp"

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <exception>
#include <filesystem>
#include <functional>
#include <memory>
#include <span>
#include <string>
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
    require(path.size() < sizeof(address.sun_path));
    std::memcpy(address.sun_path, path.c_str(), path.size() + 1U);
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
    std::thread serving {[&] {
        try {
            transport.run(stop);
        } catch (...) {
            failure = std::current_exception();
            failed.store(true, std::memory_order_release);
        }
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

    require(getFeatures(connection) == 0,
        "the accepted connection was not served by the device");

    stop = true;
    serving.join();
    if (failure)
        std::rethrow_exception(failure);

    require(devicesCreated.load() == 1,
        "the transport did not build one device for the connection");
    waitForConnectionClose(connection);
    ::close(connection);
    requireSocketPathRemoved(socketPath);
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
    std::exception_ptr failure;
    std::thread serving {[&] {
        try {
            transport.run(stop);
        } catch (...) {
            failure = std::current_exception();
            failed.store(true, std::memory_order_release);
        }
    }};

    std::this_thread::sleep_for(200ms);
    const auto begin = std::chrono::steady_clock::now();
    stop = true;
    serving.join();
    const auto elapsed = std::chrono::steady_clock::now() - begin;

    if (failure)
        std::rethrow_exception(failure);
    require(elapsed < 2s,
        "a stop did not end the listener within two seconds");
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
