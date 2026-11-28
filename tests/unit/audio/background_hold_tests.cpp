// SPDX-License-Identifier: GPL-2.0-or-later

#include "audio_background.hpp"
#include "output_claim.hpp"
#include "release_deferral.hpp"
#include "require.hpp"
#include "thread_fence.hpp"
#include "thread_nap.hpp"
#include "wait_until.hpp"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <functional>
#include <memory>
#include <optional>
#include <mutex>
#include <pthread.h>
#include <stdexcept>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {

using uml::audio::ActivityEvent;
using uml::audio::AudioBackground;
using uml::audio::BackgroundMode;
using uml::audio::Claim;
using uml::audio::Conditions;
using uml::audio::OutputPlan;
using uml::audio::PlanEffects;
using uml::audio::PlanInput;
using uml::audio::ReleaseDeferral;
using uml::audio::SessionPort;
using uml::audio::session::Acquired;
using uml::audio::session::Guard;
using uml::testing::require;

using namespace std::chrono_literals;

class CountingWaker final : public uml::audio::Waker {
public:
    void notify() const noexcept override { ++count; }
    mutable std::atomic<unsigned> count {};
};

/* ---- The hub: levels the application and the runtime set. ---- */

void theBackgroundStartsInFrontAndKeepsTheModeInForce()
{
    AudioBackground background;
    require(background.mode() == BackgroundMode::front);
    require(background.modeWord().sets == 0);
    background.setMode(BackgroundMode::media);
    require(background.mode() == BackgroundMode::media);
    require(background.modeWord().sets == 1);
    // The same mode again is a call too: it asks the output for the session
    // again.
    background.setMode(BackgroundMode::media);
    require(background.modeWord().sets == 2);
    background.setMode(BackgroundMode::paused);
    require(background.modeWord().mode == BackgroundMode::paused);
    background.setMode(BackgroundMode::front);
    require(background.modeWord().mode == BackgroundMode::front &&
        background.modeWord().sets == 4);

    require(uml::audio::validBackgroundMode(0));
    require(uml::audio::validBackgroundMode(2));
    require(!uml::audio::validBackgroundMode(-1));
    require(!uml::audio::validBackgroundMode(3));
}

/* A hold has generations: one that ends and begins again is a new one, and a
 * hold that is on is not begun again. */
void aHoldHasGenerations()
{
    AudioBackground background;
    require(!background.hold().on && background.hold().generation == 0);
    require(background.beginHold());
    require(background.hold().on && background.hold().generation == 1);
    require(!background.beginHold());
    require(background.hold().generation == 1);
    background.endHold();
    require(!background.hold().on && background.hold().generation == 1);
    background.endHold();
    require(background.beginHold());
    require(background.hold().on && background.hold().generation == 2);
    // The mode is not the hold's: both stand.
    background.setMode(BackgroundMode::media);
    require(background.hold().on && background.mode() == BackgroundMode::media);
}

void aSettingWakesTheOutputThatRegistered()
{
    AudioBackground background;
    const auto waker = std::make_shared<CountingWaker>();
    const auto other = std::make_shared<CountingWaker>();
    background.setMode(BackgroundMode::media);
    // An output that attaches is not woken: it looks at the levels with its
    // first call.
    background.setWaker(waker);
    require(waker->count == 0);
    background.setMode(BackgroundMode::paused);
    require(waker->count == 1);
    require(background.beginHold());
    require(waker->count == 2);
    require(!background.beginHold());
    require(waker->count == 2);
    background.endHold();
    require(waker->count == 3);
    // Only the waker that registered may withdraw it.
    background.clearWaker(other.get());
    background.setMode(BackgroundMode::front);
    require(waker->count == 4);
    background.clearWaker(waker.get());
    background.setMode(BackgroundMode::media);
    require(waker->count == 4);
}

void reportsReachTheObserverInOrder()
{
    AudioBackground background;
    // Nobody listens: a report is lost without harm.
    background.report(ActivityEvent::started);

    std::vector<std::pair<ActivityEvent, int>> heard;
    background.setObserver([&heard](ActivityEvent event, int detail) {
        heard.emplace_back(event, detail);
    });
    const std::vector<std::pair<ActivityEvent, int>> sent {
        {ActivityEvent::started, 0},
        {ActivityEvent::silent, 0},
        {ActivityEvent::sound, 0},
        {ActivityEvent::stopped, 0},
        {ActivityEvent::released, 0},
    };
    for (const auto& [event, detail] : sent)
        background.report(event, detail);
    require(heard == sent);

    // A new observer replaces the old one; clearing it ends the reports.
    std::vector<std::pair<ActivityEvent, int>> second;
    background.setObserver([&second](ActivityEvent event, int detail) {
        second.emplace_back(event, detail);
    });
    background.report(ActivityEvent::started);
    require(heard == sent);
    require(second.size() == 1);
    background.setObserver({});
    background.report(ActivityEvent::stopped);
    require(second.size() == 1);

    // An observer that throws does not take the output's thread with it.
    background.setObserver([](ActivityEvent, int) {
        throw std::runtime_error("an observer that fails");
    });
    background.report(ActivityEvent::started);
}

/* Once setObserver returns, the previous observer is not running: a caller
 * may release what it holds. */
void replacingTheObserverWaitsForACallInProgress()
{
    AudioBackground background;
    std::mutex lock;
    std::condition_variable changed;
    bool inside = false;
    bool leave = false;
    std::atomic<bool> finished {};
    background.setObserver([&](ActivityEvent, int) {
        std::unique_lock guard(lock);
        inside = true;
        changed.notify_all();
        changed.wait(guard, [&] { return leave; });
        finished = true;
    });
    std::thread reporter([&background] {
        background.report(ActivityEvent::released);
    });
    {
        std::unique_lock guard(lock);
        changed.wait(guard, [&] { return inside; });
    }
    std::atomic<bool> replaced {};
    std::thread replacer([&] {
        background.setObserver({});
        replaced = true;
    });
    std::this_thread::sleep_for(100ms);
    require(!replaced);
    {
        const std::lock_guard guard(lock);
        leave = true;
    }
    changed.notify_all();
    reporter.join();
    replacer.join();
    require(finished);
    require(replaced);
}

/* ---- What the host's hold waits for. ---- */

/* The device's thread is inside no call, and for a device that is attached it
 * has acknowledged the hold in force. */
void aHoldIsSettledOnlyWithTheDeviceIdleAndAcknowledged()
{
    AudioBackground background;
    const auto waker = std::make_shared<CountingWaker>();
    // No device: nothing to wait for.
    require(background.holdSettled());
    background.setWaker(waker);
    // No hold: nothing to acknowledge.
    require(background.holdSettled());
    require(background.beginHold());
    require(!background.holdSettled());
    background.acknowledgeHold(background.hold().generation - 1);
    require(!background.holdSettled());
    background.acknowledgeHold(background.hold().generation);
    require(background.holdSettled());
    {
        const AudioBackground::HoldBusy busy(&background);
        require(!background.holdSettled());
        {
            const AudioBackground::HoldBusy nested(&background);
            require(!background.holdSettled());
        }
        require(!background.holdSettled());
    }
    require(background.holdSettled());
    // A hold that ends and begins again is a new generation, which waits for
    // its own acknowledgment.
    background.endHold();
    require(background.beginHold());
    require(!background.holdSettled());
    background.acknowledgeHold(background.hold().generation);
    require(background.holdSettled());
    // An empty scope is none.
    const AudioBackground::HoldBusy none;
    require(background.holdSettled());
    // A device that is not attached owes no acknowledgment: it has no output
    // that could take the session.
    background.endHold();
    require(background.beginHold());
    require(!background.holdSettled());
    background.clearWaker(waker.get());
    require(background.holdSettled());
    // A device that goes away with its thread inside its teardown is busy
    // until the end of it, attached or not.
    {
        AudioBackground::TeardownBusy teardown(std::shared_ptr<AudioBackground>(
            &background, [](AudioBackground*) {}));
        require(background.holdSettled());
        teardown.arm();
        require(!background.holdSettled());
    }
    require(background.holdSettled());
}

/* A thread the host's hold may stop (its name says so), put where the test
 * wants it: outside every call, or inside one that holds `busy` open, with or
 * without the device still attached. */
class HeldThread final {
public:
    enum class Place { between, insideBusy, insideBusyDetached };

    HeldThread(AudioBackground& hub, std::shared_ptr<const uml::audio::Waker> waker)
        : hub_(hub)
        , waker_(std::move(waker))
        , thread_([this] { run(); })
    {
        go(Place::between);
    }

    HeldThread(const HeldThread&) = delete;
    HeldThread& operator=(const HeldThread&) = delete;

    ~HeldThread()
    {
        stop_.store(true);
        thread_.join();
    }

    void go(Place place)
    {
        wanted_.store(place);
        require(uml::testing::waitUntil(
                    [&] { return at_.load() == place; }, 5s),
            "the thread did not reach its place");
    }

private:
    void run()
    {
        (void)::pthread_setname_np("uml-test-hold");
        while (!stop_.load()) {
            const auto wanted = wanted_.load();
            if (wanted == Place::between) {
                at_.store(Place::between);
                uml::testing::nap(200);
                continue;
            }
            if (wanted == Place::insideBusyDetached)
                hub_.clearWaker(waker_.get());
            // Inside a call that the hold must not stop the thread in.
            const AudioBackground::HoldBusy busy(&hub_);
            at_.store(wanted);
            while (!stop_.load() && wanted_.load() == wanted)
                uml::testing::nap(200);
            at_.store(Place::between);
        }
    }

    AudioBackground& hub_;
    std::shared_ptr<const uml::audio::Waker> waker_;
    std::atomic<bool> stop_ {};
    std::atomic<Place> wanted_ {Place::between};
    std::atomic<Place> at_ {Place::insideBusy};
    std::thread thread_;
};

/* The production fence, with a thread that its hold stops wherever the test
 * puts it, takes the moment only when the hub says it is settled. */
bool settled(void* context) noexcept
{
    return static_cast<const AudioBackground*>(context)->holdSettled();
}

void theFenceAcceptsOnlyAMomentTheHubSettled()
{
    AudioBackground background;
    const auto waker = std::make_shared<CountingWaker>();
    background.setWaker(waker);
    require(background.beginHold());
    const auto generation = background.hold().generation;
    background.acknowledgeHold(generation);
    {
        // (a) Inside a call, attached and acknowledged: never accepted, and
        // the fence evaluated the condition and was refused.
        HeldThread thread(background, waker);
        thread.go(HeldThread::Place::insideBusy);
        uml::runtime::ThreadFence fence;
        require(!fence.hold(300, &settled, &background));
        require(fence.report().unsettled > 0,
            "the fence did not evaluate the condition");
        thread.go(HeldThread::Place::between);
        require(fence.hold(1000, &settled, &background),
            "the same thread outside a call was refused");
        fence.release();
    }
    {
        // (b) Inside a call that detached the device (its teardown): the same.
        background.setWaker(waker);
        HeldThread thread(background, waker);
        thread.go(HeldThread::Place::insideBusyDetached);
        uml::runtime::ThreadFence fence;
        require(!fence.hold(300, &settled, &background));
        require(fence.report().unsettled > 0);
        thread.go(HeldThread::Place::between);
        require(fence.hold(1000, &settled, &background));
        fence.release();
    }
    {
        // (c) Outside a call and not acknowledged: refused until it is.
        background.setWaker(waker);
        background.endHold();
        require(background.beginHold());
        HeldThread thread(background, waker);
        uml::runtime::ThreadFence fence;
        require(!fence.hold(300, &settled, &background));
        require(fence.report().unsettled > 0);
        background.acknowledgeHold(background.hold().generation);
        require(fence.hold(1000, &settled, &background),
            "an acknowledged hold outside a call was refused");
        fence.release();
    }
}

/* ---- The output's claim and plan, over a fake session. ---- */

/* The session as the system would see it: a call counts only when the guard
 * lets it through, and `beforeCheck` / `afterCheck` run where the epoch can
 * move: just before the guard is asked, and after it said yes. */
class FakePort final : public SessionPort {
public:
    Acquired acquire(Guard guard) noexcept override
    {
        ++attempts;
        if (beforeCheck)
            beforeCheck();
        if (!guard())
            return Acquired::superseded;
        if (afterCheck)
            afterCheck();
        if (next == Acquired::activated)
            ++activations;
        return next;
    }

    void release() noexcept override
    {
        ++releases;
        if (log != nullptr)
            log->push_back("release");
    }

    Acquired next {Acquired::activated};
    unsigned attempts {};
    unsigned activations {};
    unsigned releases {};
    std::function<void()> beforeCheck;
    std::function<void()> afterCheck;
    std::vector<std::string>* log {};
};

class RecordingEffects final : public PlanEffects {
public:
    void settleWorker() override { log.push_back("settleWorker"); }
    void silence() override { log.push_back("silence"); }
    void endInterruption(bool advised) override
    {
        log.push_back(advised ? "end(1)" : "end(0)");
    }
    void endWhilePaused(bool advised) override
    {
        log.push_back(advised ? "endPaused(1)" : "endPaused(0)");
    }
    void restart() override { log.push_back("restart"); }
    bool interruptedAfterEnd(bool looked) override
    {
        return endLeavesInterrupted.value_or(looked);
    }

    // What the interruption is once an end has been acted on, when it is not
    // what the look read.
    std::optional<bool> endLeavesInterrupted;
    std::vector<std::string> log;
};

struct Rig final {
    Rig()
    {
        port.log = &effects.log;
    }

    PlanInput in(BackgroundMode effective) const
    {
        PlanInput input;
        input.effective = effective;
        input.decided = epoch.load();
        return input;
    }

    /* One look: the plan runs from the inputs. */
    bool run(const PlanInput& input)
    {
        return plan.run(input, claim, effects);
    }

    /* The output at media with the session, as a pre-claim leaves it. */
    void inMedia()
    {
        auto input = in(BackgroundMode::media);
        input.modeSet = true;
        require(!run(input));
        require(claim.good() && port.activations == 1);
        effects.log.clear();
        port.log->clear();
    }

    std::atomic<std::uint64_t> epoch {};
    AudioBackground hub;
    Conditions conditions {epoch, &hub};
    FakePort port;
    Claim claim {port, conditions};
    OutputPlan plan;
    RecordingEffects effects;
};

using Log = std::vector<std::string>;

void aGoodClaimIsReusedOnlyWhenTheMediaModeAsksFor()
{
    Rig rig;
    require(rig.claim.use(false, 0) == Acquired::activated);
    require(rig.port.attempts == 1 && rig.claim.good());
    require(rig.claim.use(true, 0) == Acquired::activated);
    require(rig.port.attempts == 1, "a good claim was asked for again");
    require(rig.claim.use(false, 0) == Acquired::activated);
    require(rig.port.attempts == 2, "front reuses nothing");
    // A claim the epoch has left behind is not reused.
    ++rig.epoch;
    require(!rig.claim.good() && rig.claim.held());
    require(rig.claim.use(true, rig.epoch.load()) == Acquired::activated);
    require(rig.port.attempts == 3 && rig.claim.good());
}

/* An activation decided at an epoch is not made once the epoch moved: the
 * session layer calls the guard before its system call, and the guard says no. */
void anActivationDecidedBeforeTheEpochMovedIsNotMade()
{
    Rig rig;
    const auto decided = rig.epoch.load();
    rig.port.beforeCheck = [&] { ++rig.epoch; };
    require(rig.claim.use(false, decided) == Acquired::superseded);
    require(rig.port.activations == 0 && !rig.claim.held(),
        "a superseded activation reached the system");
    // The control: nothing moved.
    rig.port.beforeCheck = nullptr;
    require(rig.claim.use(false, rig.epoch.load()) == Acquired::activated);
    require(rig.port.activations == 1 && rig.claim.good());
    // A claim already held stays held, and no longer good.
    rig.port.beforeCheck = [&] { ++rig.epoch; };
    require(rig.claim.use(false, rig.epoch.load()) == Acquired::superseded);
    require(rig.claim.held() && !rig.claim.good());
}

void aHoldOrAPauseSupersedesAnActivation()
{
    {
        Rig rig;
        require(rig.hub.beginHold());
        require(rig.claim.use(false, 0) == Acquired::superseded);
        require(rig.port.activations == 0);
        rig.hub.endHold();
        require(rig.claim.use(false, 0) == Acquired::activated);
    }
    {
        Rig rig;
        rig.hub.setMode(BackgroundMode::paused);
        require(rig.claim.use(false, 0) == Acquired::superseded);
        require(rig.port.activations == 0);
        rig.hub.setMode(BackgroundMode::media);
        require(rig.claim.use(false, 0) == Acquired::activated);
    }
}

void aRefusedActivationLeavesAHeldClaimNotGood()
{
    Rig rig;
    require(rig.claim.use(false, 0) == Acquired::activated);
    rig.port.next = Acquired::refused;
    require(rig.claim.use(false, 0) == Acquired::refused);
    require(rig.claim.held() && !rig.claim.good(),
        "the session layer still counts the claim, which is not good");
    rig.claim.release();
    require(rig.port.releases == 1 && !rig.claim.held());
    rig.claim.release();
    require(rig.port.releases == 1, "a claim not held was given back");
}

/* Row a: paused, and not before. */
void pausedEndsTheWorkerSilencesAndGivesTheSessionBackInThatOrder()
{
    Rig rig;
    rig.inMedia();
    require(!rig.run(rig.in(BackgroundMode::paused)));
    require(rig.effects.log == Log({"settleWorker", "silence", "release"}));
    require(!rig.claim.held());
    // Paused again: nothing more.
    rig.effects.log.clear();
    require(!rig.run(rig.in(BackgroundMode::paused)));
    require(rig.effects.log.empty());
    // A hold is paused too, whatever the mode: the level, not the plan, says so.
    Rig held;
    held.inMedia();
    require(held.hub.beginHold());
    require(held.conditions.effective() == BackgroundMode::paused);
}

/* Row e: an end is acted on as the mode allows. */
void anEndIsActedOnAsTheModeAllows()
{
    Rig rig;
    auto input = rig.in(BackgroundMode::front);
    input.endPending = true;
    input.resumeAdvised = true;
    require(!rig.run(input));
    require(rig.effects.log == Log({"end(1)"}));
    rig.effects.log.clear();
    input.resumeAdvised = false;
    require(!rig.run(input));
    require(rig.effects.log == Log({"end(0)"}));
    rig.effects.log.clear();
    input.effective = BackgroundMode::paused;
    input.resumeAdvised = true;
    require(!rig.run(input));
    require(rig.effects.log == Log({"settleWorker", "silence", "endPaused(1)"}));
}

/* Row b: no longer paused under a running stream. */
void leavingPausedRestartsARunningStream()
{
    Rig rig;
    require(!rig.run(rig.in(BackgroundMode::paused)));
    rig.effects.log.clear();
    auto input = rig.in(BackgroundMode::front);
    require(!rig.run(input));
    require(rig.effects.log.empty(), "a stream that does not run was restarted");
    require(!rig.run(rig.in(BackgroundMode::paused)));
    rig.effects.log.clear();
    input.running = true;
    require(!rig.run(input));
    require(rig.effects.log == Log({"restart"}));
    // Once.
    rig.effects.log.clear();
    require(!rig.run(input));
    require(rig.effects.log.empty());
}

/* Row c: media to front keeps the session while a stream lives. */
void leavingMediaGivesTheSessionBackOnlyWithNoStreamLeft()
{
    {
        Rig rig;
        rig.inMedia();
        require(!rig.run(rig.in(BackgroundMode::front)));
        require(rig.port.releases == 1 && !rig.claim.held());
    }
    {
        Rig rig;
        rig.inMedia();
        auto input = rig.in(BackgroundMode::front);
        input.streamLive = true;
        require(!rig.run(input));
        require(rig.port.releases == 0 && rig.claim.held());
    }
}

/* Row d: the media pre-claim, at an edge. */
void theMediaPreClaimIsMadeAtAnEdgeAndNotInsideAnInterruption()
{
    {
        Rig rig;
        auto input = rig.in(BackgroundMode::media);
        input.modeSet = true;
        require(!rig.run(input));
        require(rig.port.activations == 1 && rig.claim.good());
        // Looking again claims nothing more.
        input.modeSet = false;
        require(!rig.run(input));
        require(rig.port.attempts == 1);
        // The application asks again, and the claim is good: no call.
        input.modeSet = true;
        require(!rig.run(input));
        require(rig.port.attempts == 1);
    }
    {
        // An interruption in force, or another app playing: nothing claimed.
        Rig rig;
        auto input = rig.in(BackgroundMode::media);
        input.modeSet = true;
        input.interrupted = true;
        require(!rig.run(input));
        Rig other;
        auto second = other.in(BackgroundMode::media);
        second.modeSet = true;
        second.otherAudioPlaying = true;
        require(!other.run(second));
        require(rig.port.attempts == 0 && other.port.attempts == 0);
    }
    {
        // A refusal is not asked again until the next edge.
        Rig rig;
        rig.port.next = Acquired::refused;
        auto input = rig.in(BackgroundMode::media);
        input.modeSet = true;
        require(!rig.run(input));
        input.modeSet = false;
        require(!rig.run(input));
        require(rig.port.attempts == 1);
        input.modeSet = true;
        require(!rig.run(input));
        require(rig.port.attempts == 2);
    }
}

/* A pre-claim whose guard said no is asked again, once, from fresh inputs. */
void aSupersededPreClaimIsDecidedAgain()
{
    Rig rig;
    bool first = true;
    rig.port.beforeCheck = [&] {
        if (std::exchange(first, false))
            ++rig.epoch;
    };
    auto input = rig.in(BackgroundMode::media);
    input.modeSet = true;
    require(rig.run(input), "the superseded activation was not reported");
    require(rig.port.activations == 0);
    // The caller reads its inputs again: the same edge is still owed.
    input = rig.in(BackgroundMode::media);
    require(!rig.run(input));
    require(rig.port.activations == 1 && rig.claim.good());
}

/* Row f: a claim that is no longer good, with no stream to serve, goes back,
 * with no activation asked for. */
void aStaleClaimWithNoStreamIsGivenBackInEveryMode()
{
    for (const auto mode : {BackgroundMode::front, BackgroundMode::media}) {
        Rig rig;
        require(rig.claim.use(false, 0) == Acquired::activated);
        ++rig.epoch;
        auto input = rig.in(mode);
        input.interrupted = true;
        require(!rig.run(input));
        require(rig.port.releases == 1 && !rig.claim.held());
        require(rig.port.attempts == 1, "the release asked for the session");
    }
    // Controls: a good claim, and a stream that lives, keep it.
    Rig good;
    require(good.claim.use(false, 0) == Acquired::activated);
    require(!good.run(good.in(BackgroundMode::front)));
    require(good.port.releases == 0);
    Rig live;
    require(live.claim.use(false, 0) == Acquired::activated);
    ++live.epoch;
    auto input = live.in(BackgroundMode::front);
    input.streamLive = true;
    require(!live.run(input));
    require(live.port.releases == 0 && live.claim.held());
}

/* The pre-claim at the edge that leaves the pause rests on the interruption
 * as an end read in the same look left it, not as the look found it. An end
 * that leaves the interruption in force (another app plays, say) claims
 * nothing, as before. */
void thePreClaimAtTheEndOfAHoldRestsOnTheInterruptionAnEndLeft()
{
    for (const bool endLeavesItInForce : {true, false}) {
        Rig rig;
        require(!rig.run(rig.in(BackgroundMode::paused)));
        rig.effects.log.clear();
        auto input = rig.in(BackgroundMode::media);
        input.interrupted = true;
        input.endPending = true;
        input.resumeAdvised = true;
        rig.effects.endLeavesInterrupted = endLeavesItInForce;
        require(!rig.run(input));
        if (endLeavesItInForce) {
            require(rig.port.attempts == 0 && !rig.claim.held(),
                "the output claimed the session inside an interruption");
        } else {
            require(rig.port.activations == 1 && rig.claim.good(),
                "the end of the interruption left no session for the "
                "pre-claim");
        }
    }
}

/* The pre-claim whose activation succeeds while a begin or a hold arrived: the
 * same plan gives it back, with no further input. */
void aPreClaimThatSucceedsAfterTheEpochMovedIsGivenBackInTheSamePlan()
{
    Rig rig;
    rig.port.afterCheck = [&] { ++rig.epoch; };
    auto input = rig.in(BackgroundMode::media);
    input.modeSet = true;
    require(!rig.run(input));
    require(rig.port.activations == 1 && rig.port.releases == 1 &&
        !rig.claim.held());
    // The control: the epoch stands.
    Rig control;
    auto again = control.in(BackgroundMode::media);
    again.modeSet = true;
    require(!control.run(again));
    require(control.port.releases == 0 && control.claim.good());
    // And the edge is not owed again: a new one is needed.
    rig.port.afterCheck = nullptr;
    again = rig.in(BackgroundMode::media);
    require(!rig.run(again));
    require(rig.port.attempts == 1);
}

/* A reset leaves what the application set and none of its effects, and the
 * edge a superseded pre-claim still owed is one of them. */
void aResetClaimsNothingBehindItself()
{
    Rig rig;
    bool first = true;
    rig.port.beforeCheck = [&] {
        if (std::exchange(first, false))
            ++rig.epoch;
    };
    auto input = rig.in(BackgroundMode::media);
    input.modeSet = true;
    require(rig.run(input));
    require(rig.port.attempts == 1 && rig.port.activations == 0);
    rig.plan.forget(BackgroundMode::media);
    require(!rig.run(rig.in(BackgroundMode::media)));
    require(rig.port.attempts == 1, "a request the reset ended claimed");
    // The application's next call is a new edge.
    input = rig.in(BackgroundMode::media);
    input.modeSet = true;
    require(!rig.run(input));
    require(rig.port.activations == 1);
}

/* ---- The end of the guest's stream: a release that waits for a start. ---- */

/* What the Apple output does for a stream's end, over the fake session: the
 * engine's pause is logged where the session's return is, in the order the
 * output does them. */
class EndRecorder final : public ReleaseDeferral::Effects {
public:
    EndRecorder(Rig& rig, BackgroundMode& mode)
        : rig_(rig)
        , mode_(mode)
    {
    }

    void pauseEngine() noexcept override
    {
        rig_.effects.log.push_back("pauseEngine");
    }

    void giveSessionBack() noexcept override { rig_.claim.endStream(mode_); }

private:
    Rig& rig_;
    BackgroundMode& mode_;
};

/* The output's calls for a guest's stream, in the order the device makes them
 * (start takes the release that waited over, and asks for the claim as the
 * output does), with a clock the test sets. */
struct StreamRig final {
    using Clock = ReleaseDeferral::Clock;

    explicit StreamRig(BackgroundMode mode = BackgroundMode::front)
        : mode(mode)
    {
    }

    ReleaseDeferral::Inputs inputs() const
    {
        ReleaseDeferral::Inputs in;
        in.effective = mode;
        in.claimGood = rig.claim.good();
        return in;
    }

    /* The guest's start: the session is asked for as a start asks. */
    Acquired start()
    {
        const bool kept = deferral.started();
        return rig.claim.useForStart(mode, kept, rig.epoch.load());
    }

    void release(const ReleaseDeferral::Inputs& in)
    {
        EndRecorder end(rig, mode);
        deferral.released(now, ReleaseDeferral::mustEndAtOnce(in), end);
    }

    void release() { release(inputs()); }

    void look(bool endNow = false)
    {
        EndRecorder end(rig, mode);
        deferral.look(now, endNow || ReleaseDeferral::mustEndAtOnce(inputs()), end);
    }

    void advance(Clock::duration by) { now += by; }

    Rig rig;
    BackgroundMode mode;
    ReleaseDeferral deferral;
    Clock::time_point now {Clock::time_point {} + 1000s};
};

constexpr auto bound = ReleaseDeferral::bound;

void aReleaseThatAStartFollowsInsideTheBoundKeepsTheEngineAndTheSession()
{
    StreamRig stream;
    require(stream.start() == Acquired::activated);
    require(stream.rig.port.activations == 1);
    // A guest that underruns again and again: stop, release, prepare, start.
    for (int cycle = 0; cycle < 5; ++cycle) {
        stream.advance(2s);
        stream.release();
        require(stream.deferral.pending());
        require(stream.rig.effects.log.empty(), "the engine or the session went at the release");
        stream.advance(4ms);
        stream.deferral.prepared(stream.now);
        stream.advance(6ms);
        require(stream.start() == Acquired::activated);
        require(!stream.deferral.pending());
        // The output's thread looks on, wherever its timer fell.
        stream.advance(bound * 3);
        stream.look();
    }
    require(stream.rig.port.attempts == 1 && stream.rig.port.activations == 1,
        "the session was asked for again by a start inside the bound");
    require(stream.rig.port.releases == 0 && stream.rig.claim.good());
    require(stream.rig.effects.log.empty());
}

void aReleaseThatNoStartFollowsGivesBothBackAfterTheBound()
{
    StreamRig stream;
    require(stream.start() == Acquired::activated);
    stream.release();
    stream.advance(bound - 1ms);
    stream.look();
    require(stream.deferral.pending() && stream.rig.effects.log.empty());
    stream.advance(1ms);
    stream.look();
    require(!stream.deferral.pending());
    require(stream.rig.effects.log == Log({"pauseEngine", "release"}),
        "the engine is paused, then the session goes back");
    require(stream.rig.port.releases == 1 && !stream.rig.claim.held());
    // Once.
    stream.advance(10s);
    stream.look();
    require(stream.rig.effects.log == Log({"pauseEngine", "release"}));
    // A start after the bound asks for the session again, as it always did.
    require(stream.start() == Acquired::activated);
    require(stream.rig.port.attempts == 2 && stream.rig.port.activations == 2);
}

void theMediaModeKeepsTheSessionWhenTheReleaseIsPerformed()
{
    StreamRig stream(BackgroundMode::media);
    require(stream.start() == Acquired::activated);
    stream.release();
    // The media mode reuses the claim whether or not a release waited.
    stream.advance(bound);
    stream.look();
    require(stream.rig.effects.log == Log({"pauseEngine"}));
    require(stream.rig.claim.good() && stream.rig.port.releases == 0);
    require(stream.start() == Acquired::activated);
    require(stream.rig.port.attempts == 1);
}

void aPrepareMovesTheBoundForAStreamThatNeverStarts()
{
    StreamRig stream;
    require(stream.start() == Acquired::activated);
    stream.release();
    stream.advance(bound - 100ms);
    stream.deferral.prepared(stream.now);
    // The release's own bound has passed; the prepare's has not.
    stream.advance(150ms);
    stream.look();
    require(stream.deferral.pending() && stream.rig.effects.log.empty());
    stream.advance(bound - 150ms);
    stream.look();
    require(stream.rig.effects.log == Log({"pauseEngine", "release"}),
        "a stream that was prepared and never started kept the session");
    // A prepare with no release waiting waits for nothing.
    stream.deferral.prepared(stream.now);
    require(!stream.deferral.pending());
}

void whatTheOutputOwesAtOnceIsStillDoneAtOnce()
{
    using Inputs = ReleaseDeferral::Inputs;
    const auto reasons = std::vector<std::pair<std::string, std::function<void(Inputs&)>>> {
        {"the host paused or holds the output",
            [](Inputs& in) { in.effective = BackgroundMode::paused; }},
        {"the session is not the output's (never claimed, or taken)",
            [](Inputs& in) { in.claimGood = false; }},
        {"the output could not run the stream", [](Inputs& in) { in.faulted = true; }},
        {"an interruption stands", [](Inputs& in) { in.interrupted = true; }},
        {"the stream plays muted", [](Inputs& in) { in.muted = true; }},
        {"the output waits for a route or a session",
            [](Inputs& in) { in.waitingForOutput = true; }},
        {"the session is being taken back on another thread",
            [](Inputs& in) { in.resuming = true; }},
    };
    for (const auto& [reason, change] : reasons) {
        StreamRig stream;
        require(stream.start() == Acquired::activated);
        auto in = stream.inputs();
        require(!ReleaseDeferral::mustEndAtOnce(in));
        change(in);
        require(ReleaseDeferral::mustEndAtOnce(in), reason);
        stream.release(in);
        require(!stream.deferral.pending(), reason);
        require(stream.rig.effects.log == Log({"pauseEngine", "release"}), reason);
        require(stream.rig.port.releases == 1, reason);
    }
}

/* A release that waits is ended at the next look when the output must end it
 * after all: the host holds the guest, the system takes the session, or an
 * interruption begins. */
void aWaitingReleaseEndsAtOnceWhenTheOutputMustEndItAfterAll()
{
    {
        // The system takes the session: the epoch moves, the claim is not good.
        StreamRig stream;
        require(stream.start() == Acquired::activated);
        stream.release();
        ++stream.rig.epoch;
        stream.advance(10ms);
        stream.look();
        require(!stream.deferral.pending());
        require(stream.rig.effects.log == Log({"pauseEngine", "release"}));
    }
    {
        // The media mode keeps a good claim, and gives back one the system took.
        StreamRig stream(BackgroundMode::media);
        require(stream.start() == Acquired::activated);
        stream.release();
        ++stream.rig.epoch;
        stream.advance(10ms);
        stream.look();
        require(stream.rig.effects.log == Log({"pauseEngine", "release"}));
        require(!stream.rig.claim.held());
    }
    {
        // The host holds the guest: the plan paused the output and gave the
        // session back; the release that waited does not give it back twice.
        StreamRig stream;
        require(stream.start() == Acquired::activated);
        stream.release();
        stream.mode = BackgroundMode::paused;
        require(!stream.rig.run(stream.rig.in(BackgroundMode::paused)));
        require(!stream.rig.claim.held() && stream.rig.port.releases == 1);
        stream.rig.effects.log.clear();
        stream.look();
        require(!stream.deferral.pending());
        require(stream.rig.port.releases == 1, "the session was given back twice");
    }
    {
        // A stale claim that a start meets is asked for again.
        StreamRig stream;
        require(stream.start() == Acquired::activated);
        stream.release();
        ++stream.rig.epoch;
        require(stream.start() == Acquired::activated);
        require(stream.rig.port.attempts == 2, "a claim the system took was reused");
    }
}

void aTeardownWithAReleaseWaitingLeavesNothingBehind()
{
    StreamRig stream;
    require(stream.start() == Acquired::activated);
    stream.release();
    require(stream.deferral.pending());
    // The output's reset: the stream's end is dropped, and the session goes
    // back in every mode.
    stream.deferral.forget();
    stream.rig.claim.release();
    require(!stream.deferral.pending());
    require(stream.rig.port.releases == 1 && !stream.rig.claim.held());
    // The timer that was armed for it fires into nothing.
    stream.rig.effects.log.clear();
    stream.advance(10s);
    stream.look();
    require(stream.rig.effects.log.empty(), "a torn-down output ended a stream");
    require(stream.rig.port.releases == 1);
    // And a stream that is set up again ends the wait the same way.
    StreamRig again;
    require(again.start() == Acquired::activated);
    again.release();
    again.deferral.forget();
    require(!again.deferral.pending() && !again.deferral.started());
}

} // namespace

int main()
{
    theBackgroundStartsInFrontAndKeepsTheModeInForce();
    aHoldHasGenerations();
    aSettingWakesTheOutputThatRegistered();
    reportsReachTheObserverInOrder();
    replacingTheObserverWaitsForACallInProgress();
    aHoldIsSettledOnlyWithTheDeviceIdleAndAcknowledged();
    theFenceAcceptsOnlyAMomentTheHubSettled();
    aGoodClaimIsReusedOnlyWhenTheMediaModeAsksFor();
    anActivationDecidedBeforeTheEpochMovedIsNotMade();
    aHoldOrAPauseSupersedesAnActivation();
    aRefusedActivationLeavesAHeldClaimNotGood();
    pausedEndsTheWorkerSilencesAndGivesTheSessionBackInThatOrder();
    anEndIsActedOnAsTheModeAllows();
    leavingPausedRestartsARunningStream();
    leavingMediaGivesTheSessionBackOnlyWithNoStreamLeft();
    theMediaPreClaimIsMadeAtAnEdgeAndNotInsideAnInterruption();
    aSupersededPreClaimIsDecidedAgain();
    aStaleClaimWithNoStreamIsGivenBackInEveryMode();
    thePreClaimAtTheEndOfAHoldRestsOnTheInterruptionAnEndLeft();
    aPreClaimThatSucceedsAfterTheEpochMovedIsGivenBackInTheSamePlan();
    aResetClaimsNothingBehindItself();
    aReleaseThatAStartFollowsInsideTheBoundKeepsTheEngineAndTheSession();
    aReleaseThatNoStartFollowsGivesBothBackAfterTheBound();
    theMediaModeKeepsTheSessionWhenTheReleaseIsPerformed();
    aPrepareMovesTheBoundForAStreamThatNeverStarts();
    whatTheOutputOwesAtOnceIsStillDoneAtOnce();
    aWaitingReleaseEndsAtOnceWhenTheOutputMustEndItAfterAll();
    aTeardownWithAReleaseWaitingLeavesNothingBehind();
    return EXIT_SUCCESS;
}
