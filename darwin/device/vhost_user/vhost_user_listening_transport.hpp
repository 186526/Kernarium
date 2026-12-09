// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "socket_paths.hpp"
#include "unique_descriptor.hpp"
#include "vhost_user_device.hpp"

#include <atomic>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <string>

namespace uml::gpu {

struct ListeningTransportOptions final {
    std::filesystem::path socketPath;
    std::string transportDescription;
};

/* Listens on a filesystem Unix socket and serves each accepted connection
 * with a server built from a fresh device, until the stop flag is set. */
class VhostUserListeningTransport final {
public:
    using DeviceFactory =
        std::function<std::unique_ptr<uml::virtio::VhostUserDevice>()>;

    VhostUserListeningTransport(
        ListeningTransportOptions options, DeviceFactory factory);
    ~VhostUserListeningTransport();

    VhostUserListeningTransport(const VhostUserListeningTransport&) = delete;
    VhostUserListeningTransport& operator=(const VhostUserListeningTransport&) =
        delete;

    void run(const std::atomic_bool& stopRequested,
             const std::function<void()>& ready = {});

    [[nodiscard]] const std::filesystem::path& socketPath() const noexcept;

private:
    ListeningTransportOptions options_;
    DeviceFactory factory_;
    std::optional<uml::device::SocketPath> cleanup_;
    UniqueDescriptor listener_;
};

} // namespace uml::gpu
