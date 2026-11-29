// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <atomic>
#include <chrono>
#include <cstdint>
#include <thread>

namespace uml::platform {

/* How long the application held the guest's vCPU threads down and how long it
 * raised them, for the session record's checkpoint (runtime/session_record.hpp)
 * to write per row, so that a report says whether a guest's sound ran with its
 * vCPUs lifted: the background throttle the application applies to a guest
 * that runs unseen (the system's background policy), and the raise of its
 * quality of service for a sound behind the screen (an override of the carriers').
 * Each is a total since the process began, counting the stretch in progress,
 * in nanoseconds on one steady clock; the record differences two readings.
 *
 * The runtime notes a change where it applies it, after the threads have
 * changed: a throttle or a raise is in force while at least one thread holds
 * it. The notes are rare (a few a minute at most) and take turns; the reader
 * takes no lock and waits for nothing. One copy per image, and the
 * application's runtime and the record share an image. */
struct BackgroundFigures final {
    std::uint64_t throttle_ns {};
    std::uint64_t raise_ns {};
};

namespace detail {

/* Nanoseconds on the steady clock, never 0. */
[[nodiscard]] inline std::uint64_t backgroundNanoseconds() noexcept
{
    return static_cast<std::uint64_t>(
        std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch())
            .count()) + 1U;
}

/* The time one condition has been in force: its total and, while it stands,
 * when it began (0: it does not). The writers take turns under a flag; the
 * reader takes nothing and never waits: it reads a consistent pair by the
 * writers' sequence number and, if a writer stays in the middle of an update
 * past a bounded number of looks (it cannot, but the checkpoint must not
 * hang), answers the total alone. */
class Meter final {
public:
    void note(bool inForce, std::uint64_t nowNs) noexcept
    {
        while (writing_.test_and_set(std::memory_order_acquire))
            std::this_thread::yield();
        auto total = total_.load(std::memory_order_relaxed);
        auto since = since_.load(std::memory_order_relaxed);
        if (inForce ? since == 0 : since != 0) {
            sequence_.fetch_add(1, std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_release);
            if (inForce) {
                since = nowNs;
            } else {
                total += nowNs > since ? nowNs - since : 0;
                since = 0;
            }
            total_.store(total, std::memory_order_relaxed);
            since_.store(since, std::memory_order_relaxed);
            sequence_.fetch_add(1, std::memory_order_release);
        }
        writing_.clear(std::memory_order_release);
    }

    [[nodiscard]] std::uint64_t read(std::uint64_t nowNs) const noexcept
    {
        constexpr int looks = 1000;
        for (int look = 0; look < looks; ++look) {
            const auto before = sequence_.load(std::memory_order_acquire);
            if ((before & 1U) != 0)
                continue;
            const auto total = total_.load(std::memory_order_relaxed);
            const auto since = since_.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (sequence_.load(std::memory_order_relaxed) == before)
                return total + (since != 0 && nowNs > since ? nowNs - since : 0);
        }
        return total_.load(std::memory_order_relaxed);
    }

    /* Forgets everything: for a test of the figure itself. */
    void clear() noexcept
    {
        while (writing_.test_and_set(std::memory_order_acquire))
            std::this_thread::yield();
        sequence_.fetch_add(1, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        total_.store(0, std::memory_order_relaxed);
        since_.store(0, std::memory_order_relaxed);
        sequence_.fetch_add(1, std::memory_order_release);
        writing_.clear(std::memory_order_release);
    }

private:
    std::atomic_flag writing_;
    std::atomic<std::uint64_t> sequence_ {0};
    std::atomic<std::uint64_t> total_ {0};
    std::atomic<std::uint64_t> since_ {0};
};

inline Meter throttleMeter;
inline Meter raiseMeter;

} // namespace detail

/* The throttle is in force (some thread is held down), or is not. */
inline void noteBackgroundThrottle(
    bool inForce, std::uint64_t nowNs = detail::backgroundNanoseconds()) noexcept
{
    detail::throttleMeter.note(inForce, nowNs);
}

/* The raise is in force (some thread is raised), or is not. */
inline void noteBackgroundRaise(
    bool inForce, std::uint64_t nowNs = detail::backgroundNanoseconds()) noexcept
{
    detail::raiseMeter.note(inForce, nowNs);
}

[[nodiscard]] inline BackgroundFigures backgroundFigures(
    std::uint64_t nowNs = detail::backgroundNanoseconds()) noexcept
{
    return {detail::throttleMeter.read(nowNs), detail::raiseMeter.read(nowNs)};
}

/* For a test of the figures: nothing was ever in force. */
inline void forgetBackgroundFigures() noexcept
{
    detail::throttleMeter.clear();
    detail::raiseMeter.clear();
}

} // namespace uml::platform
