// SPDX-License-Identifier: Apache-2.0

#define LOG_TAG "andarium.bluetooth"

#include "HostLink.hpp"

#include <linux/vm_sockets.h>
#include <log/log.h>
#include <poll.h>
#include <sys/eventfd.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstring>
#include <utility>

namespace andarium::bluetooth {
using android::base::unique_fd;

namespace {
Millis monotonic_ms() {
    timespec now{};
    clock_gettime(CLOCK_MONOTONIC, &now);
    return Millis(now.tv_sec) * 1000 + now.tv_nsec / 1000000;
}
}  // namespace

HostLink::HostLink(StackPort& port)
    : port_(port), wake_(eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK)), core_(*this) {}

HostLink::~HostLink() {
    if (thread_.joinable()) {
        quit_ = true;
        eventfd_write(wake_.get(), 1);
        thread_.join();
    }
}

void HostLink::start() {
    if (wake_ < 0) {
        ALOGE("cannot create the wake descriptor: %s", strerror(errno));
        return;
    }
    thread_ = std::thread([this] { serve(); });
}

InitStatus HostLink::initialize() {
    Actions actions;
    InitStatus status;
    {
        std::lock_guard lock(mutex_);
        status = core_.initialize(monotonic_ms(), actions);
    }
    run(actions);
    // The link thread wakes to learn of the 30 s deadline.
    eventfd_write(wake_.get(), 1);
    return status;
}

void HostLink::close() {
    Actions actions;
    {
        std::lock_guard lock(mutex_);
        core_.close(actions);
    }
    run(actions);
}

void HostLink::command(std::span<const uint8_t> packet) {
    Actions actions;
    {
        std::lock_guard lock(mutex_);
        core_.command_from_stack(packet, actions);
    }
    run(actions);
}

void HostLink::acl(std::span<const uint8_t> packet) {
    Actions actions;
    {
        std::lock_guard lock(mutex_);
        core_.acl_from_stack(packet, actions);
    }
    run(actions);
}

// Called with the mutex held, by the core. The descriptor is not blocking: a
// full socket buffer is waited out for write_timeout at most, and a frame that
// has not gone whole by then ends the stream, so the host never reads half of
// one and then another.
bool HostLink::write(std::span<const uint8_t> frame) {
    if (stream_fd_ < 0) return false;
    const Millis deadline = monotonic_ms() + write_timeout;
    std::size_t done = 0;
    while (done < frame.size()) {
        const auto sent = ::send(stream_fd_, frame.data() + done, frame.size() - done, MSG_DONTWAIT | MSG_NOSIGNAL);
        if (sent > 0) {
            done += std::size_t(sent);
            continue;
        }
        if (sent < 0 && errno == EINTR) continue;
        if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            const Millis remaining = deadline - monotonic_ms();
            if (remaining <= 0) break;
            pollfd waiting{stream_fd_, POLLOUT, 0};
            poll(&waiting, 1, int(remaining));
            continue;
        }
        break;
    }
    if (done == frame.size()) return true;
    ALOGW("a frame did not go to the host (%zu of %zu): %s", done, frame.size(), strerror(errno));
    return false;
}

void HostLink::run(Actions& actions) {
    for (const auto& action : actions) {
        switch (action.kind) {
            case Action::Kind::init_complete:
                port_.init_complete(action.status);
                break;
            case Action::Kind::event_to_stack:
                port_.event(action.packet);
                break;
            case Action::Kind::acl_to_stack:
                port_.acl(action.packet);
                break;
            case Action::Kind::drop_stream: {
                // The link thread sees the end of the stream and closes it.
                std::lock_guard lock(mutex_);
                if (stream_fd_ >= 0) shutdown(stream_fd_, SHUT_RDWR);
                break;
            }
            case Action::Kind::exit_process:
                // A stack is open and the host is gone: the stack hears of its
                // HAL's death, restarts Bluetooth, and init restarts this HAL.
                ALOGW("the host is gone while the stack is open: exiting");
                _exit(1);
        }
    }
    actions.clear();
}

void HostLink::end_stream(unique_fd& stream, FrameReader& reader, bool& hello_seen) {
    Actions actions;
    {
        std::lock_guard lock(mutex_);
        stream_fd_ = -1;
        core_.stream_lost(actions);
    }
    stream.reset();
    reader.reset();
    hello_seen = false;
    run(actions);
}

// Waits for a connection, a frame, a deadline or the wake descriptor. The
// service starts at boot whether or not a host ever connects and then blocks
// with no timeout.
void HostLink::serve() {
    unique_fd listener(socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0));
    sockaddr_vm address{};
    address.svm_family = AF_VSOCK;
    address.svm_cid = VMADDR_CID_ANY;
    address.svm_port = port;
    if (listener < 0 || bind(listener.get(), reinterpret_cast<sockaddr*>(&address), sizeof(address)) ||
        listen(listener.get(), 1)) {
        ALOGE("cannot listen on vsock port %u: %s", port, strerror(errno));
        return;
    }
    unique_fd stream;
    FrameReader reader(Direction::from_host);
    bool hello_seen = false;
    std::array<uint8_t, 512> buffer;
    for (;;) {
        int timeout = -1;
        {
            std::lock_guard lock(mutex_);
            if (const auto deadline = core_.deadline()) {
                timeout = int(std::clamp<Millis>(*deadline - monotonic_ms(), 0, 60000));
            }
        }
        pollfd descriptors[] = {{wake_.get(), POLLIN, 0}, {listener.get(), POLLIN, 0}, {stream.get(), POLLIN, 0}};
        const auto ready = poll(descriptors, 3, timeout);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0) {
            ALOGE("poll failed, the link ends: %s", strerror(errno));
            return;
        }
        if (descriptors[0].revents & POLLIN) {
            // The destructor sets quit_ and writes; initialize writes alone, to
            // have the deadline it set looked at.
            eventfd_t value = 0;
            eventfd_read(wake_.get(), &value);
            if (quit_) return;
        }
        {
            Actions actions;
            {
                std::lock_guard lock(mutex_);
                core_.tick(monotonic_ms(), actions);
            }
            run(actions);
        }
        // The stream first, so that a host that dropped is seen to have gone
        // before another one is turned away for the sake of it.
        if (stream >= 0 && descriptors[2].revents != 0) {
            const auto count = recv(stream.get(), buffer.data(), buffer.size(), MSG_DONTWAIT);
            if (count < 0 && (errno == EINTR || errno == EAGAIN)) continue;
            if (count <= 0) {
                ALOGI("host disconnected");
                end_stream(stream, reader, hello_seen);
                continue;
            }
            Actions actions;
            const auto intact = [&] {
                std::lock_guard lock(mutex_);
                const auto first = [&] {
                    if (!hello_seen) {
                        hello_seen = true;
                        core_.host_hello(actions);
                    }
                };
                const bool good = reader.feed(std::span(buffer).first(std::size_t(count)), [&](const Frame& frame) {
                    first();
                    core_.host_frame(frame, actions);
                });
                if (good && reader.hello_done()) first();
                return good;
            }();
            run(actions);
            if (!intact) {
                ALOGW("host sent bytes that are not a frame of the wire");
                end_stream(stream, reader, hello_seen);
            }
            continue;
        }
        if (descriptors[1].revents & POLLIN) {
            sockaddr_vm peer{};
            socklen_t length = sizeof(peer);
            unique_fd accepted(accept4(listener.get(), reinterpret_cast<sockaddr*>(&peer), &length,
                                       SOCK_CLOEXEC | SOCK_NONBLOCK));
            if (accepted < 0) continue;
            // Only the host application may connect, and only one at a time.
            if (peer.svm_cid != VMADDR_CID_HOST) {
                ALOGW("a connection from CID %u was refused", peer.svm_cid);
                continue;
            }
            if (stream >= 0) {
                ALOGW("a second host connection was refused");
                continue;
            }
            stream = std::move(accepted);
            reader.reset();
            hello_seen = false;
            bool sent;
            {
                std::lock_guard lock(mutex_);
                stream_fd_ = stream.get();
                core_.stream_accepted(monotonic_ms());
                sent = write(hello());
            }
            if (sent) {
                ALOGI("host connected");
            } else {
                end_stream(stream, reader, hello_seen);
            }
        }
    }
}
}  // namespace andarium::bluetooth
