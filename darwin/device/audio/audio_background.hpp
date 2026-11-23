// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "period_clock.hpp"

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <utility>

namespace uml::audio {

/* How the sound output behaves while the application that hosts the guest is
 * not in front. The values are the runtime API's
 * (KERNARIUM_RUNTIME_AUDIO_BACKGROUND_*). */
enum class BackgroundMode : std::uint8_t {
    // The output as it is in front: a stream's release gives the audio
    // session back.
    front = 0,
    // The guest is paused or about to be: the output plays nothing, holds no
    // audio session and lets the device pace the guest, so that the system
    // can suspend the application even if the guest kept sounding.
    paused = 1,
    // The guest keeps playing media: the output keeps the audio session when
    // a stream is released, until the guest is quiesced, so that a guest that
    // starts a stream again after a pause needs no new activation from the
    // background.
    media = 2,
};

[[nodiscard]] constexpr bool validBackgroundMode(int value) noexcept
{
    return value >= static_cast<int>(BackgroundMode::front) &&
        value <= static_cast<int>(BackgroundMode::media);
}

/* What the output reports of the guest's sound, in the order it happened. The
 * values are the runtime API's (KERNARIUM_RUNTIME_AUDIO_EVENT_*). */
enum class ActivityEvent : std::uint8_t {
    // The guest started its playback stream (PCM_START).
    started = 0,
    // The guest stopped it (PCM_STOP), or the guest's sound device was reset
    // while it ran.
    stopped = 1,
    // The guest released it (PCM_RELEASE), or the device was reset: nothing
    // is queued and the output owes the guest nothing.
    released = 2,
    // The running stream has played digital silence for `silenceFrames`.
    silent = 3,
    // A running stream that was reported silent played sound again.
    sound = 4,
    // The system took the audio session from the output (a call, Siri,
    // another application's audio). iOS only.
    interruptionBegan = 5,
    // The system said the interruption is over; the detail is 1 when it
    // recommends resuming and 0 when it does not. iOS only.
    interruptionEnded = 6,
    // The device the output played on is gone (headphones removed). iOS only.
    routeLost = 7,
};

/* Digital silence is reported after this many frames (60 s at 48 kHz). */
inline constexpr std::uint64_t silenceFrames = 60ULL * 48000ULL;

/* The mode and the activity channel between the host application and the
 * guest's sound device, which live as long as the process: the application
 * sets the mode and the observer, the device and the output read the mode and
 * report to the observer.
 *
 * Own it with std::make_shared. The setters are for any thread. report() is
 * for the thread of the device that owns the output, which reports in the
 * order things happen; the observer runs on it and must return promptly. */
class AudioBackground final {
public:
    using Observer = std::function<void(ActivityEvent event, int detail)>;

    /* The mode in force and how many times it was set, so that the output sees
     * a repeat of the same mode too: asking for the media mode again claims
     * the audio session again, which is how the application prepares the
     * output for a remote command before it wakes the guest. */
    struct Setting final {
        BackgroundMode mode {BackgroundMode::front};
        std::uint32_t generation {};
    };

    /* Sets the mode and wakes the output, which applies it on its own thread. */
    void setMode(BackgroundMode mode) noexcept
    {
        auto current = setting_.load(std::memory_order_acquire);
        std::uint64_t next {};
        do {
            next = (((current >> 8) + 1U) << 8) |
                static_cast<std::uint64_t>(mode);
        } while (!setting_.compare_exchange_weak(
            current, next, std::memory_order_acq_rel));
        std::shared_ptr<const Waker> waker;
        {
            const std::lock_guard lock(wakerLock_);
            waker = waker_;
        }
        if (waker)
            waker->notify();
    }

    [[nodiscard]] Setting setting() const noexcept
    {
        const auto value = setting_.load(std::memory_order_acquire);
        return {
            .mode = static_cast<BackgroundMode>(value & 0xffU),
            .generation = static_cast<std::uint32_t>(value >> 8),
        };
    }

    [[nodiscard]] BackgroundMode mode() const noexcept
    {
        return setting().mode;
    }

    /* Sets, or with an empty function clears, the one observer. Once it
     * returns, no call of the previous observer is running or will start, so
     * what that observer holds may be released; an observer must not call
     * this. */
    void setObserver(Observer observer)
    {
        const std::lock_guard lock(observerLock_);
        observer_ = std::move(observer);
    }

    void report(ActivityEvent event, int detail = 0) noexcept
    {
        const std::lock_guard lock(observerLock_);
        if (!observer_)
            return;
        try {
            observer_(event, detail);
        } catch (...) {
            // An observer that throws must not take the audio thread with it.
        }
    }

    /* The output's wake-up for a change of the mode. */
    void setWaker(std::shared_ptr<const Waker> waker)
    {
        const std::lock_guard lock(wakerLock_);
        waker_ = std::move(waker);
    }

    void clearWaker(const Waker* expected)
    {
        const std::lock_guard lock(wakerLock_);
        if (waker_.get() == expected)
            waker_.reset();
    }

private:
    // The generation in the high bits, the mode in the low byte.
    std::atomic<std::uint64_t> setting_ {};
    std::mutex observerLock_;
    Observer observer_;
    std::mutex wakerLock_;
    std::shared_ptr<const Waker> waker_;
};

} // namespace uml::audio
