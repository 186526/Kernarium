// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "audio_background.hpp"

namespace uml::audio {

/* The audio session, as the output asks the system for it. The Apple output's
 * is audio_session.hpp's acquire() and release() for playback; a test's is a
 * fake that records the order of the calls. */
class SessionPort {
public:
    virtual ~SessionPort() = default;
    [[nodiscard]] virtual bool acquire() noexcept = 0;
    virtual void release() noexcept = 0;
};

/* The output's claim on the audio session and what each background mode does
 * with it. The output asks for the session when its stream starts and gives it
 * back when the stream ends; the mode decides whether the end of a stream
 * gives it back at all:
 *
 * - front gives it back, as the output always did;
 * - paused never has it: the output plays nothing and holds nothing, so that
 *   the system can suspend the application;
 * - media keeps it when the stream is released or configured again, and gives
 *   it back only when the guest is quiesced (release()), the output fails, or
 *   the mode changes with no stream left. A guest that was paused for longer
 *   than Android's output standby and starts a stream again then needs no new
 *   activation, which the system may refuse an application in the background.
 *   A claim the lease holds is reused, not asked for again, while it lasts;
 *   the system taking the session (lost()) ends it.
 *
 * Every call is for the device thread, which owns the output. */
class SessionLease final {
public:
    /* What the output must do besides the session when the mode changes. */
    struct Change final {
        // The mode just became paused: the output was stopped, and then the
        // session given back.
        bool silence {};
        // The mode just stopped being paused: a stream that runs plays again.
        bool resume {};
    };

    explicit SessionLease(SessionPort& port) noexcept
        : port_(port)
    {
    }

    [[nodiscard]] BackgroundMode mode() const noexcept { return mode_; }
    [[nodiscard]] bool paused() const noexcept
    {
        return mode_ == BackgroundMode::paused;
    }
    [[nodiscard]] bool held() const noexcept { return held_; }

    /* Asks the system for the session. A paused lease never does: it answers
     * no without asking. The media mode reuses a claim it holds. */
    [[nodiscard]] bool acquire() noexcept
    {
        if (paused())
            return false;
        if (held_ && mode_ == BackgroundMode::media)
            return true;
        if (!port_.acquire())
            return false;
        held_ = true;
        return true;
    }

    /* A thread that took the session for the output hands it over. */
    void adopt() noexcept { held_ = true; }

    /* The system took the session from the output (an interruption): the
     * claim is gone, and the next acquire() asks again. */
    void lost() noexcept { held_ = false; }

    /* The guest released its stream or set it up again. */
    void streamEnded() noexcept
    {
        if (mode_ != BackgroundMode::media)
            release();
    }

    /* The session goes back, whatever the mode: the guest was quiesced or the
     * device reset, or the output failed. */
    void release() noexcept
    {
        held_ = false;
        port_.release();
    }

    /* The mode in force, with nothing done: a device reset ends what the
     * earlier requests were about, but not the host's setting. */
    void remember(BackgroundMode next) noexcept { mode_ = next; }

    /* The host asked for `next`; `streamLive` says a stream is prepared or
     * runs, which needs the session in every mode but paused, and `mayClaim`
     * that the output may take the session now (it has no interruption to
     * wait out). Entering paused calls `silence`, which stops the output's
     * I/O, before the session goes back. The same mode again changes nothing
     * but, for media, claims a session the lease lost. */
    template <class Silence>
    [[nodiscard]] Change setMode(BackgroundMode next, bool streamLive,
        bool mayClaim, Silence&& silence) noexcept
    {
        const auto previous = mode_;
        mode_ = next;
        Change change;
        switch (next) {
        case BackgroundMode::paused:
            // Whatever the lease believes, a paused output holds nothing.
            if (previous != BackgroundMode::paused) {
                change.silence = true;
                silence();
                release();
            }
            break;
        case BackgroundMode::media:
            change.resume = previous == BackgroundMode::paused;
            if (!held_ && mayClaim)
                (void)acquire();
            break;
        case BackgroundMode::front:
            change.resume = previous == BackgroundMode::paused;
            if (previous == BackgroundMode::media && held_ && !streamLive)
                release();
            break;
        }
        return change;
    }

    [[nodiscard]] Change setMode(BackgroundMode next, bool streamLive,
        bool mayClaim = true) noexcept
    {
        return setMode(next, streamLive, mayClaim, [] {});
    }

private:
    SessionPort& port_;
    BackgroundMode mode_ {BackgroundMode::front};
    bool held_ {};
};

} // namespace uml::audio
