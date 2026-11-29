// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "audio_background.hpp"
#include "pcm_silence.hpp"
#include "playback_mute_clock.hpp"

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <span>

namespace uml::audio {

/* The output's rest: the engine pauses while the application says the media
 * session it keeps is paused and the guest writes only digital silence, so
 * that the system sees the output stop (a paused session has a Now Playing
 * card that says so). Only the engine rests, never the audio session. The
 * guest's periods keep completing on the rest clock at the rate the output
 * would have kept, the guest's clock runs on, and the output restarts inline,
 * on the device's thread, at the first period that is not silent or when the
 * application says the session is no longer paused.
 *
 * The rest is for the media mode and that signal alone (`armed`): a window's
 * silence in the media mode without the signal, a playing session's silent
 * passage, the front mode and the paused mode never rest, and for them the
 * sink does what it did before. The silence is counted from when the rest is
 * armed, for at least `silenceBound` and the whole buffer the guest has
 * queued, so that a rest never cuts a period that is audible. Device thread
 * only. */
class OutputRest final {
public:
    using Clock = MuteClock::Clock;

    // How long the guest must write only digital silence, at the least.
    static constexpr std::chrono::milliseconds silenceBound {150};

    /* What the sink does for the rest. */
    class Effects {
    public:
        /* Stops the player and pauses the engine, with the handlers of the
         * periods the player holds standing down: the periods the sink holds
         * are the rest clock's from here. */
        virtual void pause() = 0;
        /* Hands the periods the sink holds to the player, oldest first, and
         * starts the engine and the player again, as the guest's own start
         * would. */
        virtual void resume() = 0;
        /* How many periods the sink holds. */
        [[nodiscard]] virtual std::size_t held() const = 0;
        /* Completes the oldest period the sink holds as played. */
        virtual void complete() = 0;

    protected:
        ~Effects() = default;
    };

    /* What becomes of the period the guest gave. */
    enum class Verdict : std::uint8_t {
        // The sink plays it as it always did.
        play,
        // The sink holds it: the rest clock completes it.
        held,
        // The rest ended with it and the output has restarted: the sink has
        // handed it to the player with the periods it held.
        resumed,
    };

    /* Whether the output may rest at all: the media mode and the
     * application's word that the media session is paused. A hold on the
     * guest reads as the paused mode, which plays nothing already. */
    [[nodiscard]] static constexpr bool armed(
        BackgroundMode effective, bool mediaPaused) noexcept
    {
        return effective == BackgroundMode::media && mediaPaused;
    }

    // The stream's own figures, from its parameters.
    void configure(std::uint32_t sampleRate, std::uint32_t periodFrames,
        std::size_t periodCount) noexcept
    {
        clock_ = MuteClock(sampleRate, periodFrames);
        periodFrames_ = periodFrames;
        const std::uint64_t byTime = static_cast<std::uint64_t>(sampleRate) *
            static_cast<std::uint64_t>(silenceBound.count()) / 1000U;
        boundFrames_ = std::max<std::uint64_t>(byTime,
            static_cast<std::uint64_t>(periodFrames) * periodCount);
        silentFrames_ = 0;
        resting_ = false;
    }

    [[nodiscard]] bool resting() const noexcept { return resting_; }

    // When the next held period is due on the rest clock.
    [[nodiscard]] Clock::time_point deadline() const noexcept
    {
        return clock_.deadline();
    }

    /* The sink accepted a period, and holds it. `idle` says that it held no
     * other: the rest clock then starts a stretch of its own. */
    [[nodiscard]] Verdict arrived(bool armed, std::span<const std::uint8_t> pcm,
        bool idle, Clock::time_point now, Effects& effects)
    {
        if (resting_) {
            if (armed && digitalSilence(pcm)) {
                if (idle)
                    clock_.restart(now);
                return Verdict::held;
            }
            // The period that ends the rest is not one the clock completes.
            end(now, effects, 1);
            return Verdict::resumed;
        }
        if (!armed || !digitalSilence(pcm)) {
            silentFrames_ = 0;
            return Verdict::play;
        }
        silentFrames_ += periodFrames_;
        if (silentFrames_ < boundFrames_)
            return Verdict::play;
        resting_ = true;
        clock_.restart(now);
        effects.pause();
        return Verdict::held;
    }

    // A period came with the rest not armed: any silence counted is void.
    void disarmed() noexcept { silentFrames_ = 0; }

    /* A look at the levels outside a period: the output restarts when the
     * rest is no longer armed. */
    void look(bool armed, Clock::time_point now, Effects& effects)
    {
        if (armed)
            return;
        silentFrames_ = 0;
        if (resting_)
            end(now, effects, 0);
    }

    // Completes the periods that are due on the rest clock, oldest first.
    void service(Clock::time_point now, Effects& effects)
    {
        if (resting_)
            drain(now, effects, 0);
    }

    /* The stream ends, restarts by itself, or the guest is gone: no rest, and
     * the engine is not touched. */
    void forget() noexcept
    {
        resting_ = false;
        silentFrames_ = 0;
    }

private:
    // Completes the periods that are due, and leaves `keep` of the newest.
    void drain(Clock::time_point now, Effects& effects, std::size_t keep)
    {
        while (effects.held() > keep && clock_.take(now))
            effects.complete();
    }

    // The periods that fell due before the restart complete on time, not
    // after it.
    void end(Clock::time_point now, Effects& effects, std::size_t keep)
    {
        drain(now, effects, keep);
        resting_ = false;
        silentFrames_ = 0;
        effects.resume();
    }

    MuteClock clock_;
    std::uint32_t periodFrames_ {};
    std::uint64_t boundFrames_ {};
    std::uint64_t silentFrames_ {};
    bool resting_ {};
};

} // namespace uml::audio
