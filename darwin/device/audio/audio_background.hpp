// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "period_clock.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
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
    // The guest gave a running stream digital silence for `silenceFrames`, as
    // many streams as that took: the count is the output's, so a stream that
    // is stopped, released and opened again does not restart it. Said once.
    silent = 3,
    // After `silent`, the first audible period the guest gives a running
    // stream, on any stream, also a new one that was never itself reported.
    // Said once per change from silence to sound. An audible period before
    // any report restarts the count; only a device reset does too.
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
 * What the application tells the output is kept as a short list of commands,
 * which the output applies on its own thread in the order they were given: a
 * mode, and that the guest was quiesced. A mode set before a quiesce and one
 * set after it are different requests (the second claims the session the
 * first's quiesce gave back), so they are not merged. A repeat of the same
 * kind with nothing between is merged.
 *
 * Own it with std::make_shared. The setters are for any thread. report() is
 * for the thread of the device that owns the output, which reports in the
 * order things happen; the observer runs on it and must return promptly. */
class AudioBackground final {
public:
    using Observer = std::function<void(ActivityEvent event, int detail)>;

    /* One thing the application told the output. */
    struct Command final {
        enum class Kind : std::uint8_t {
            // The output's behaviour in the background is `mode` from now on.
            mode,
            // The guest was quiesced: nothing of its is left for the output
            // to keep, so the audio session goes back.
            quiesced,
        };

        Kind kind {Kind::mode};
        BackgroundMode mode {BackgroundMode::front};
        std::uint64_t sequence {};
    };

    /* The commands not yet taken, oldest first. A list that overflows loses
     * its oldest; the mode in force is kept apart, so the output still ends in
     * the right mode. */
    struct Commands final {
        static constexpr std::size_t capacity = 16;

        std::array<Command, capacity> items {};
        std::size_t count {};
    };

    /* The mode in force, and the sequence of the last command: what an output
     * that starts now accounts for without replaying the history. `set` is
     * false until the application has told the output anything. */
    struct Snapshot final {
        BackgroundMode mode {BackgroundMode::front};
        std::uint64_t sequence {};
        bool set {};
    };

    /* The guest's output state as the device last published it: the stream
     * (started, stopped or released) and the silence (silent or sound), one
     * pair written by one store and read by one load, so a reader never sees a
     * stream of one moment with a silence of another. Released and sound
     * until a device publishes. */
    struct Activity final {
        ActivityEvent stream {ActivityEvent::released};
        ActivityEvent silence {ActivityEvent::sound};

        [[nodiscard]] friend bool operator==(
            const Activity&, const Activity&) = default;
    };

    /* For the device, on its thread, after a change of either half and before
     * it reports the event. */
    void publishActivity(Activity next) noexcept
    {
        activity_.store(pack(next), std::memory_order_release);
    }

    [[nodiscard]] Activity activity() const noexcept
    {
        const auto word = activity_.load(std::memory_order_acquire);
        return {static_cast<ActivityEvent>(word & 0xffU),
            static_cast<ActivityEvent>((word >> 8U) & 0xffU)};
    }

    /* Sets the mode and wakes the output, which applies it on its own thread. */
    void setMode(BackgroundMode mode) noexcept
    {
        push({.kind = Command::Kind::mode, .mode = mode}, mode);
    }

    /* The guest was quiesced, and no stream of it is left to keep the session
     * for. The application calls it once its quiesce has succeeded. */
    void quiesced() noexcept
    {
        push({.kind = Command::Kind::quiesced}, std::nullopt);
    }

    [[nodiscard]] Snapshot snapshot() const noexcept
    {
        const std::lock_guard lock(commandLock_);
        return {.mode = mode_, .sequence = sequence_, .set = sequence_ != 0};
    }

    [[nodiscard]] BackgroundMode mode() const noexcept
    {
        return snapshot().mode;
    }

    /* The sequence of the last command: cheap, for the output's every turn. */
    [[nodiscard]] std::uint64_t sequence() const noexcept
    {
        return latest_.load(std::memory_order_acquire);
    }

    /* The commands after the sequence `applied`, oldest first; `applied`
     * becomes the sequence of the last one. */
    [[nodiscard]] Commands take(std::uint64_t& applied) const noexcept
    {
        Commands taken;
        const std::lock_guard lock(commandLock_);
        for (std::size_t index = 0; index < count_; ++index) {
            const auto& command = list_[(first_ + index) % Commands::capacity];
            if (command.sequence > applied)
                taken.items[taken.count++] = command;
        }
        applied = std::max(applied, sequence_);
        return taken;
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

    /* The output's wake-up for a command. An output that attaches after the
     * application has told the process anything is woken at once, so that it
     * applies the mode in force (a saved media request claims the session)
     * though no stream will ask it to. */
    void setWaker(std::shared_ptr<const Waker> waker)
    {
        const auto fresh = waker;
        {
            const std::lock_guard lock(wakerLock_);
            waker_ = std::move(waker);
        }
        if (fresh && sequence() != 0)
            fresh->notify();
    }

    void clearWaker(const Waker* expected)
    {
        const std::lock_guard lock(wakerLock_);
        if (waker_.get() == expected)
            waker_.reset();
    }

private:
    [[nodiscard]] static std::uint64_t pack(Activity activity) noexcept
    {
        return static_cast<std::uint64_t>(activity.stream) |
            (static_cast<std::uint64_t>(activity.silence) << 8U);
    }

    std::atomic<std::uint64_t> activity_ {
        pack({ActivityEvent::released, ActivityEvent::sound})};

    void push(Command command, std::optional<BackgroundMode> mode) noexcept
    {
        {
            const std::lock_guard lock(commandLock_);
            command.sequence = ++sequence_;
            if (mode)
                mode_ = *mode;
            // Nothing between two commands of a kind: the later one stands
            // for both.
            const bool merged = count_ != 0 &&
                list_[(first_ + count_ - 1) % Commands::capacity].kind ==
                    command.kind;
            if (merged) {
                list_[(first_ + count_ - 1) % Commands::capacity] = command;
            } else {
                if (count_ == Commands::capacity) {
                    first_ = (first_ + 1) % Commands::capacity;
                    --count_;
                }
                list_[(first_ + count_) % Commands::capacity] = command;
                ++count_;
            }
            latest_.store(sequence_, std::memory_order_release);
        }
        std::shared_ptr<const Waker> waker;
        {
            const std::lock_guard lock(wakerLock_);
            waker = waker_;
        }
        if (waker)
            waker->notify();
    }

    mutable std::mutex commandLock_;
    std::array<Command, Commands::capacity> list_ {};
    std::size_t first_ {};
    std::size_t count_ {};
    std::uint64_t sequence_ {};
    BackgroundMode mode_ {BackgroundMode::front};
    std::atomic<std::uint64_t> latest_ {};
    std::mutex observerLock_;
    Observer observer_;
    std::mutex wakerLock_;
    std::shared_ptr<const Waker> waker_;
};

} // namespace uml::audio
