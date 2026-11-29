// SPDX-License-Identifier: GPL-2.0-or-later

#include "audio_background.hpp"
#include "playback_rest.hpp"
#include "require.hpp"

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <memory>
#include <utility>
#include <vector>

namespace {

using uml::audio::AudioBackground;
using uml::audio::BackgroundMode;
using uml::audio::OutputRest;
using uml::testing::require;
using Verdict = OutputRest::Verdict;
using Clock = OutputRest::Clock;
using namespace std::chrono;

constexpr std::uint32_t sampleRate = 48000;
constexpr std::uint32_t periodFrames = 1024;
constexpr std::size_t periodBytes = periodFrames * 4;
constexpr std::size_t slots = 4;
const Clock::time_point origin {seconds(1000)};

/* One period of the guest's sound: digital silence, or a sound. */
std::vector<std::uint8_t> period(bool silent, std::size_t offset = 17)
{
    std::vector<std::uint8_t> pcm(periodBytes, 0);
    if (!silent)
        pcm[offset] = 1;
    return pcm;
}

const auto silence = period(true);
const auto sound = period(false);

/* The sink as the rest sees it: the periods it holds, the engine, and what
 * the rest asked of it. */
struct Sink final : OutputRest::Effects {
    OutputRest rest;
    Clock::time_point now = origin;
    std::deque<int> queue;
    std::vector<int> completed;
    int paused {};
    int resumed {};
    // How long the engine's start blocks the device thread.
    nanoseconds startBlock {};
    // The periods the engine held when the rest began, and the time it was
    // started again, for what a row asks.
    std::size_t heldAtResume {};
    Clock::time_point resumedAt {};
    int next {};

    Sink() { rest.configure(sampleRate, periodFrames, slots); }

    void pause() override { ++paused; }
    void resume() override
    {
        ++resumed;
        heldAtResume = queue.size();
        now += startBlock;
        resumedAt = now;
    }
    [[nodiscard]] std::size_t held() const override { return queue.size(); }
    void complete() override
    {
        completed.push_back(queue.front());
        queue.pop_front();
    }

    /* The guest gives a period; the sink holds it first, as it does. */
    Verdict give(bool armed, const std::vector<std::uint8_t>& pcm)
    {
        queue.push_back(next++);
        return rest.arrived(armed, pcm, queue.size() == 1, now, *this);
    }
};

/* Only the media mode with the application's word arms the rest. */
void onlyTheMediaModeWithTheSignalIsArmed()
{
    for (const auto mode : {BackgroundMode::front, BackgroundMode::paused,
             BackgroundMode::media}) {
        for (const bool signal : {false, true}) {
            require(OutputRest::armed(mode, signal) ==
                    (mode == BackgroundMode::media && signal),
                "armed is the media mode and the signal");
        }
    }
}

/* The hub's level: false until set, the output is woken by a change only. */
void theHubKeepsTheLevelAndWakesOnAChange()
{
    struct Waker final : uml::audio::Waker {
        void notify() const noexcept override { ++count; }
        mutable int count {};
    };
    auto waker = std::make_shared<Waker>();
    AudioBackground hub;
    hub.setWaker(waker);
    require(!hub.mediaPaused(), "the session is not said paused at first");
    hub.setMediaPaused(true);
    require(hub.mediaPaused() && waker->count == 1, "a change wakes the output");
    hub.setMediaPaused(true);
    require(waker->count == 1, "the same word wakes nothing");
    hub.setMediaPaused(false);
    require(!hub.mediaPaused() && waker->count == 2, "and so does the end");
    // The mode's own word is not touched by it.
    require(hub.modeWord().sets == 0 && hub.mode() == BackgroundMode::front,
        "the mode and its count stand");
}

/* Not armed, whatever the guest writes and for however long: the sink plays
 * every period as it did, and the rest asks nothing of it. This is the game's
 * silence in a window (the media mode, no signal), a playing session's silent
 * passage, the front mode and the paused mode. */
void withoutTheSignalNothingChanges()
{
    Sink sink;
    for (int index = 0; index < 5000; ++index) {
        const bool silent = index % 7 != 0 || index > 100;
        require(sink.give(false, silent ? silence : sound) == Verdict::play,
            "an unarmed period is played");
        sink.queue.clear();
        require(!sink.rest.resting(), "no rest");
        sink.now += microseconds(21333);
    }
    require(sink.paused == 0 && sink.resumed == 0, "the engine is not asked");
}

/* The silence counts from the arming, for the bound and the whole buffer: 150
 * ms at 48 kHz is 7200 frames, eight periods of 1024. */
void restsAfterTheBoundOfSilence()
{
    Sink sink;
    for (int index = 0; index < 7; ++index)
        require(sink.give(true, silence) == Verdict::play,
            "a period short of the bound is played");
    require(sink.paused == 0 && !sink.rest.resting(), "no rest yet");
    require(sink.give(true, silence) == Verdict::held,
        "the period that completes the bound is the rest clock's");
    require(sink.paused == 1 && sink.rest.resting(), "the engine rests once");
    require(sink.give(true, silence) == Verdict::held,
        "the next silent period is held");
    require(sink.paused == 1, "and the engine is not paused again");
}

/* A buffer longer than the bound waits for the whole of it, so that no period
 * that is audible is still queued when the engine pauses. */
void aLongBufferIsWaitedForWhole()
{
    // 8 periods of 4096 frames (85 ms each): 32768 frames, far beyond 7200.
    Sink sink;
    sink.rest.configure(sampleRate, 4096, 8);
    const auto big = std::vector<std::uint8_t>(4096 * 4, 0);
    for (int index = 0; index < 7; ++index)
        require(sink.rest.arrived(true, big, true, sink.now, sink) ==
                Verdict::play,
            "seven of eight periods are not the whole buffer");
    require(sink.rest.arrived(true, big, true, sink.now, sink) == Verdict::held,
        "the eighth is");
}

/* A sound before the bound starts the count again, and so does a period that
 * is not armed. */
void aSoundOrADisarmedPeriodStartsTheCountAgain()
{
    Sink sink;
    for (int index = 0; index < 7; ++index)
        (void)sink.give(true, silence);
    require(sink.give(true, sound) == Verdict::play, "a sound is played");
    for (int index = 0; index < 7; ++index)
        require(sink.give(true, silence) == Verdict::play, "counting again");
    require(sink.paused == 0, "no rest yet");
    sink.rest.disarmed();
    for (int index = 0; index < 7; ++index)
        require(sink.give(true, silence) == Verdict::play,
            "counting again after a disarmed period");
    require(sink.paused == 0, "still none");
    require(sink.give(true, silence) == Verdict::held, "and then the rest");
}

/* The rest ends at the first period that is not silent: the clock completes
 * what is due, the engine restarts once, and the sound is the player's with
 * the periods that were held. */
void restartsAtTheFirstSound()
{
    Sink sink;
    for (int index = 0; index < 8; ++index)
        (void)sink.give(true, silence);
    require(sink.rest.resting(), "at rest");
    sink.now += milliseconds(100);
    for (int index = 0; index < 3; ++index)
        require(sink.give(true, silence) == Verdict::held, "silence is held");
    sink.now += milliseconds(10);
    const auto before = sink.queue.size();
    require(sink.give(true, sound) == Verdict::resumed,
        "a sound ends the rest");
    require(sink.resumed == 1 && !sink.rest.resting(), "the engine restarts once");
    // What fell due before the restart completed on the clock, and the sound
    // that ended the rest was left to the player, last.
    require(!sink.completed.empty(), "the due periods completed");
    require(sink.queue.back() == static_cast<int>(before),
        "the new period is held for the player, newest");
    require(std::is_sorted(sink.completed.begin(), sink.completed.end()),
        "completed in order");
    // A period that follows is played, and counts afresh.
    require(sink.give(true, silence) == Verdict::play, "then it plays");
}

/* A silent period that comes when the signal is gone also ends the rest. */
void aPeriodWithoutTheSignalEndsTheRest()
{
    Sink sink;
    for (int index = 0; index < 8; ++index)
        (void)sink.give(true, silence);
    sink.now += milliseconds(30);
    require(sink.give(false, silence) == Verdict::resumed,
        "silence without the signal restarts the engine");
    require(sink.resumed == 1 && !sink.rest.resting(), "once");
}

/* A look that finds the rest no longer armed restarts the engine at once,
 * and a look that finds it armed does nothing. */
void aLookEndsTheRestWhenTheSignalGoes()
{
    Sink sink;
    for (int index = 0; index < 8; ++index)
        (void)sink.give(true, silence);
    sink.rest.look(true, sink.now, sink);
    require(sink.resumed == 0 && sink.rest.resting(), "still armed: at rest");
    sink.now += milliseconds(50);
    sink.rest.look(false, sink.now, sink);
    require(sink.resumed == 1 && !sink.rest.resting(), "restarted");
    require(!sink.completed.empty() && sink.completed.size() < 8,
        "the periods that were due completed first");
    sink.rest.look(false, sink.now, sink);
    require(sink.resumed == 1, "a second look restarts nothing");
}

/* The rest clock completes the periods one period duration apart, oldest
 * first, and no earlier. */
void theRestClockCompletesOnTheSchedule()
{
    Sink sink;
    for (int index = 0; index < 8; ++index)
        (void)sink.give(true, silence);
    require(sink.queue.size() == 8, "nothing completed yet");
    sink.rest.service(sink.now + microseconds(21332), sink);
    require(sink.completed.empty(), "none is due a hair early");
    sink.rest.service(sink.now + microseconds(21334), sink);
    require(sink.completed == std::vector<int> {0}, "the first is due");
    sink.rest.service(sink.now + milliseconds(70), sink);
    require(sink.completed == std::vector<int>({0, 1, 2}),
        "three are due by 70 ms, in order");
    require(sink.rest.deadline() ==
            sink.now + nanoseconds(4 * 21'333'333 + 1),
        "the next stays on the original schedule");
}

/* A stream that ends, a reset and a mute forget the rest without touching the
 * engine. */
void forgetEndsTheRestWithoutTheEngine()
{
    Sink sink;
    for (int index = 0; index < 8; ++index)
        (void)sink.give(true, silence);
    sink.rest.forget();
    require(!sink.rest.resting() && sink.resumed == 0, "no rest, no restart");
    // The count starts again.
    for (int index = 0; index < 7; ++index)
        require(sink.give(true, silence) == Verdict::play, "counting again");
}

/* The guest's side of a restart that blocks the engine for a while. The guest
 * keeps its buffer full: it gives a period whenever one has completed. The
 * player completes a period one period duration after the one before; the
 * rest clock completes at the same rate; the guest pauses its media (silence),
 * and plays again `soundAfter` periods later. The restart takes `block`.
 * Returns when each period completed. */
struct Guest final : OutputRest::Effects {
    OutputRest rest;
    Clock::time_point now = origin;
    bool engineRunning = true;
    nanoseconds block {};
    struct Held {
        int id {};
        Clock::time_point due {}; // the player's completion time
    };
    std::deque<Held> queue;
    Clock::time_point playerClear = origin;
    std::vector<std::pair<int, Clock::time_point>> done;
    int next {};
    int restarted {};
    nanoseconds duration() const
    {
        return nanoseconds(static_cast<std::int64_t>(periodFrames) *
            1'000'000'000 / sampleRate);
    }

    Guest() { rest.configure(sampleRate, periodFrames, slots); }

    void pause() override { engineRunning = false; }
    void resume() override
    {
        ++restarted;
        // The engine's start blocks this thread; the periods go to the player
        // in order, and it plays them from the moment it runs.
        now += block;
        engineRunning = true;
        playerClear = now;
        for (auto& period : queue) {
            playerClear += duration();
            period.due = playerClear;
        }
    }
    [[nodiscard]] std::size_t held() const override { return queue.size(); }
    void complete() override
    {
        done.emplace_back(queue.front().id, now);
        queue.pop_front();
    }

    void give(bool armed, bool silent)
    {
        queue.push_back({next, now});
        const int id = next++;
        const auto verdict = rest.arrived(
            armed, silent ? silence : sound, queue.size() == 1, now, *this);
        if (verdict == Verdict::play) {
            playerClear = std::max(playerClear, now) + duration();
            for (auto& period : queue) {
                if (period.id == id)
                    period.due = playerClear;
            }
        }
    }

    /* Runs the guest: `lead` audible periods, then `silent` periods of
     * silence with the signal, then sound again, `total` periods in all. The
     * guest gives one whenever its buffer has room. */
    void run(int lead, int silentPeriods, int total)
    {
        const auto silentAt = [&](int index) {
            return index >= lead && index < lead + silentPeriods;
        };
        for (int index = 0; index < static_cast<int>(slots); ++index)
            give(true, silentAt(index));
        while (next < total) {
            // The next completion: the player's, or the rest clock's.
            Clock::time_point at;
            if (rest.resting()) {
                at = rest.deadline();
            } else {
                at = queue.front().due;
            }
            now = std::max(now, at);
            if (rest.resting()) {
                rest.service(now, *this);
            } else {
                done.emplace_back(queue.front().id, queue.front().due);
                queue.pop_front();
            }
            while (queue.size() < slots && next < total)
                give(true, silentAt(next));
        }
    }
};

/* The restart takes `block`: the periods the guest gave still complete in
 * order, and none completes more than the block and one period late, however
 * long the guest goes on. */
void aBlockedRestartCompletesTheGuestsPeriodsInOrderAndNoLaterThanTheBlock()
{
    constexpr int lead = 10;
    constexpr int silent = 30;
    constexpr int total = 80;
    Guest reference;
    reference.run(lead, silent, total);
    require(reference.restarted == 1 && reference.done.size() >= 70,
        "the reference run rests once and restarts");
    for (const auto block : {milliseconds(0), milliseconds(30),
             milliseconds(75), milliseconds(210)}) {
        Guest guest;
        guest.block = block;
        guest.run(lead, silent, total);
        require(guest.restarted == 1, "one restart");
        require(guest.done.size() == reference.done.size(),
            "the same periods completed");
        for (std::size_t index = 1; index < guest.done.size(); ++index) {
            require(guest.done[index].first > guest.done[index - 1].first,
                "periods complete in the order the guest gave them");
            require(guest.done[index].second >= guest.done[index - 1].second,
                "and their times do not go back");
        }
        nanoseconds worst {};
        for (std::size_t index = 0; index < guest.done.size(); ++index) {
            worst = std::max(worst,
                guest.done[index].second - reference.done[index].second);
        }
        std::printf("restart blocked %lld ms: latest period %.1f ms late\n",
            static_cast<long long>(block.count()),
            duration<double, std::milli>(worst).count());
        require(worst <= block + guest.duration(),
            "no period is later than the block and one period");
        require(worst >= block - guest.duration(),
            "and the block is felt");
        const auto last = guest.done.size() - 1;
        require(guest.done[last].second - reference.done[last].second <=
                block + guest.duration(),
            "the lateness does not build up");
    }
}

} // namespace

int main()
{
    onlyTheMediaModeWithTheSignalIsArmed();
    theHubKeepsTheLevelAndWakesOnAChange();
    withoutTheSignalNothingChanges();
    restsAfterTheBoundOfSilence();
    aLongBufferIsWaitedForWhole();
    aSoundOrADisarmedPeriodStartsTheCountAgain();
    restartsAtTheFirstSound();
    aPeriodWithoutTheSignalEndsTheRest();
    aLookEndsTheRestWhenTheSignalGoes();
    theRestClockCompletesOnTheSchedule();
    forgetEndsTheRestWithoutTheEngine();
    aBlockedRestartCompletesTheGuestsPeriodsInOrderAndNoLaterThanTheBlock();
    return 0;
}
