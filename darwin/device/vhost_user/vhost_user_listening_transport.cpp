// SPDX-License-Identifier: GPL-2.0-or-later
#include "vhost_user_listening_transport.hpp"

#include "platform/descriptor.hpp"
#include "vhost_user_server.hpp"

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <string>
#include <utility>

#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

namespace uml::gpu {
namespace {

/* The stop flag is set by another thread and cannot wake this poll, so the
 * interval bounds how long a stop takes to reach the listener. */
constexpr int stopPollTimeoutMilliseconds = 100;

void validateSocketPath(const std::filesystem::path& socketPath)
{
    const std::string path = socketPath.string();
    if (!socketPath.is_absolute())
        throw std::invalid_argument {
            "VhostUser transport socket path " + path + " is not absolute"};
    if (socketPath.lexically_normal() != socketPath)
        throw std::invalid_argument {
            "VhostUser transport socket path " + path + " is not normal"};
    const std::string fileName = socketPath.filename().string();
    if (fileName.empty() || fileName == "." || fileName == "..")
        throw std::invalid_argument {
            "VhostUser transport socket path " + path + " names no entry"};
    if (path.size() + 1U > sizeof(sockaddr_un::sun_path))
        throw std::invalid_argument {
            "VhostUser transport socket path " + path + " does not fit a "
            "Unix socket address"};
}

} // namespace

VhostUserListeningTransport::VhostUserListeningTransport(
    ListeningTransportOptions options,
    DeviceFactory factory)
    : options_ {std::move(options)}
    , factory_ {std::move(factory)}
{
}

VhostUserListeningTransport::~VhostUserListeningTransport() = default;

void VhostUserListeningTransport::run(
    const std::atomic_bool& stopRequested,
    const std::function<void()>& ready)
{
    validateSocketPath(options_.socketPath);
    const std::string path = options_.socketPath.string();

    struct stat existing {};
    if (::lstat(path.c_str(), &existing) == 0)
        throw std::runtime_error {
            "VhostUser transport socket path " + path +
            " already exists; refusing to replace it"};
    if (errno != ENOENT)
        throw std::runtime_error {
            "VhostUser transport socket path inspection failed: " +
            std::string {std::strerror(errno)}};

    listener_.reset(::socket(AF_UNIX, SOCK_STREAM, 0));
    if (listener_.get() < 0)
        throw std::runtime_error {
            "VhostUser transport socket creation failed: " +
            std::string {std::strerror(errno)}};
    uml::platform::configureDescriptorOrThrow(
        listener_.get(), {.closeOnExec = true}, "vhost-user listener");

    sockaddr_un address {};
    address.sun_family = AF_UNIX;
    std::memcpy(address.sun_path, path.c_str(), path.size() + 1U);

    /* Another user must not be able to connect to this socket, so its node
     * must never exist with a wider mode: bind under a private umask and
     * narrow it again before listen() makes it connectable. */
    const mode_t previousMask = ::umask(0177);
    const int bound = ::bind(
        listener_.get(),
        reinterpret_cast<const sockaddr*>(&address),
        sizeof(address));
    const int bindError = errno;
    ::umask(previousMask);
    if (bound != 0)
        throw std::runtime_error {
            "VhostUser transport bind " + path + " failed: " +
            std::string {std::strerror(bindError)}};

    cleanup_.emplace(options_.socketPath);
    cleanup_->adopt();

    if (::chmod(path.c_str(), 0600) != 0)
        throw std::runtime_error {
            "VhostUser transport socket permission update failed: " +
            std::string {std::strerror(errno)}};

    if (::listen(listener_.get(), 1) != 0)
        throw std::runtime_error {
            "VhostUser transport listen failed: " +
            std::string {std::strerror(errno)}};
    uml::platform::configureDescriptorOrThrow(
        listener_.get(),
        {.nonblocking = true},
        "nonblocking vhost-user listener");

    while (!stopRequested.load()) {
        pollfd descriptors[1] {
            {.fd = listener_.get(), .events = POLLIN, .revents = 0}};
        const int readyCount =
            ::poll(descriptors, 1, stopPollTimeoutMilliseconds);
        if (readyCount < 0) {
            if (errno == EINTR)
                continue;
            throw std::runtime_error {
                "VhostUser transport poll failed: " +
                std::string {std::strerror(errno)}};
        }
        if (readyCount == 0 || (descriptors[0].revents & POLLIN) == 0)
            continue;

        UniqueDescriptor connection {
            ::accept(listener_.get(), nullptr, nullptr)};
        if (connection.get() < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)
                continue;
            throw std::runtime_error {
                "VhostUser transport accept failed: " +
                std::string {std::strerror(errno)}};
        }
        if (!uml::platform::configureDescriptor(
                connection.get(),
                {.closeOnExec = true, .nonblocking = true, .noSigpipe = true})) {
            std::fprintf(
                stderr,
                "VhostUser transport client rejected: %s\n",
                std::strerror(errno));
            continue;
        }

        VhostUserServer server {factory_()};
        server.runConnected(
            connection.release(),
            stopRequested,
            ready,
            options_.transportDescription);
    }

    cleanup_.reset();
    listener_.reset();
}

const std::filesystem::path& VhostUserListeningTransport::socketPath()
    const noexcept
{
    return options_.socketPath;
}

} // namespace uml::gpu
