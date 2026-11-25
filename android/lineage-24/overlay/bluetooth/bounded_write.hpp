// SPDX-License-Identifier: Apache-2.0
//
// One frame to the host stream in at most `timeout`, whatever the descriptor
// does: the clock is read before every attempt, so that a send that moves a few
// bytes at a time, or one that is interrupted, cannot carry the write past its
// deadline; a frame that has not gone whole by then is not completed, and the
// caller ends the stream, so the host never reads half of a frame and then
// another. The system calls are the caller's: `send(ptr, size)` is send(2) with
// MSG_DONTWAIT (errno set when it returns below zero), `wait(ms)` waits for the
// stream to be writable for at most that long, and `now()` is the monotonic
// clock. No Android dependency.
#pragma once

#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <span>
#include <sys/types.h>

namespace andarium::bluetooth {
template <typename Send, typename Wait, typename Now>
bool write_bounded(std::span<const uint8_t> frame, int64_t timeout, Send&& send, Wait&& wait, Now&& now) {
    const int64_t deadline = now() + timeout;
    std::size_t done = 0;
    while (done < frame.size()) {
        const int64_t remaining = deadline - now();
        if (remaining <= 0) return false;
        const ssize_t sent = send(frame.data() + done, frame.size() - done);
        if (sent > 0) {
            done += std::size_t(sent);
            continue;
        }
        if (sent < 0 && errno == EINTR) continue;
        if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            wait(remaining);
            continue;
        }
        return false;
    }
    return true;
}
}  // namespace andarium::bluetooth
