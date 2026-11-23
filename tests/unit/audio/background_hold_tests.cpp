// SPDX-License-Identifier: GPL-2.0-or-later

#include "audio_background.hpp"
#include "require.hpp"
#include "session_lease.hpp"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {

using uml::audio::ActivityEvent;
using uml::audio::AudioBackground;
using uml::audio::BackgroundMode;
using uml::audio::SessionLease;
using uml::testing::require;

using namespace std::chrono_literals;

/* The audio session as the tests see it: the calls, in order, and whether the
 * system grants it. */
class FakeSession final : public uml::audio::SessionPort {
public:
    bool acquire() noexcept override
    {
        calls.push_back("acquire");
        return grant;
    }

    void release() noexcept override { calls.push_back("release"); }

    [[nodiscard]] bool called(std::initializer_list<const char*> expected) const
    {
        return std::vector<std::string>(expected.begin(), expected.end()) ==
            calls;
    }

    std::vector<std::string> calls;
    bool grant {true};
};

class CountingWaker final : public uml::audio::Waker {
public:
    void notify() const noexcept override { ++count; }
    mutable std::atomic<unsigned> count {};
};

void theBackgroundStartsInFrontAndCountsEverySetting()
{
    AudioBackground background;
    require(background.mode() == BackgroundMode::front);
    require(background.setting().generation == 0);
    background.setMode(BackgroundMode::media);
    require(background.mode() == BackgroundMode::media);
    require(background.setting().generation == 1);
    // The same mode again is a new setting: it asks the output to claim the
    // session again.
    background.setMode(BackgroundMode::media);
    require(background.setting().generation == 2);
    background.setMode(BackgroundMode::paused);
    require(background.setting().mode == BackgroundMode::paused);
    require(background.setting().generation == 3);
    background.setMode(BackgroundMode::front);
    require(background.setting().mode == BackgroundMode::front);
    require(background.setting().generation == 4);

    require(uml::audio::validBackgroundMode(0));
    require(uml::audio::validBackgroundMode(2));
    require(!uml::audio::validBackgroundMode(-1));
    require(!uml::audio::validBackgroundMode(3));
}

void aSettingWakesTheOutputThatRegistered()
{
    AudioBackground background;
    const auto waker = std::make_shared<CountingWaker>();
    const auto other = std::make_shared<CountingWaker>();
    background.setMode(BackgroundMode::media);
    require(waker->count == 0);
    background.setWaker(waker);
    background.setMode(BackgroundMode::paused);
    require(waker->count == 1);
    // Only the waker that registered may withdraw it.
    background.clearWaker(other.get());
    background.setMode(BackgroundMode::front);
    require(waker->count == 2);
    background.clearWaker(waker.get());
    background.setMode(BackgroundMode::media);
    require(waker->count == 2);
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
        {ActivityEvent::interruptionBegan, 0},
        {ActivityEvent::interruptionEnded, 1},
        {ActivityEvent::interruptionEnded, 0},
        {ActivityEvent::routeLost, 0},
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

void inFrontEveryEndOfAStreamGivesTheSessionBack()
{
    FakeSession session;
    SessionLease lease(session);
    require(lease.mode() == BackgroundMode::front);
    require(lease.acquire());
    require(lease.held());
    lease.streamEnded();
    require(!lease.held());
    require(lease.acquire());
    lease.release();
    require(session.called({"acquire", "release", "acquire", "release"}));
}

void theMediaModeKeepsTheSessionUntilTheGuestIsQuiesced()
{
    FakeSession session;
    SessionLease lease(session);
    // Media mode with nothing held claims the session at once.
    const auto change = lease.setMode(BackgroundMode::media, false);
    require(!change.silence && !change.resume);
    require(lease.held());
    require(session.called({"acquire"}));

    // The guest's stream is released and set up again (Android's output
    // standby, and the guest's next stream): the session stays.
    lease.streamEnded();
    require(lease.held());
    require(lease.acquire());
    lease.streamEnded();
    require(lease.held());
    require(!session.called({"acquire", "release"}));
    for (std::size_t index = 0; index < session.calls.size(); ++index)
        require(session.calls[index] == "acquire");

    // The guest is quiesced, or the device reset: it goes back.
    lease.release();
    require(!lease.held());
    require(session.calls.back() == "release");
    require(session.calls.size() == 3);
}

void askingForTheMediaModeAgainClaimsALostSession()
{
    FakeSession session;
    SessionLease lease(session);
    (void)lease.setMode(BackgroundMode::media, false);
    require(session.called({"acquire"}));
    // Held: the same mode again asks for nothing.
    (void)lease.setMode(BackgroundMode::media, false);
    require(session.called({"acquire"}));
    // The guest was quiesced; a remote Play asks for the mode again before
    // the guest wakes, and the session is claimed first.
    lease.release();
    (void)lease.setMode(BackgroundMode::media, false);
    require(session.called({"acquire", "release", "acquire"}));
    require(lease.held());

    // The system refuses: nothing is held, and the guest's own start asks
    // again.
    lease.release();
    session.grant = false;
    (void)lease.setMode(BackgroundMode::media, false);
    require(!lease.held());
    session.grant = true;
    require(lease.acquire());
    require(lease.held());
}

void leavingTheMediaModeGivesTheSessionBackOnlyWithNoStreamLeft()
{
    {
        FakeSession session;
        SessionLease lease(session);
        (void)lease.setMode(BackgroundMode::media, false);
        const auto change = lease.setMode(BackgroundMode::front, false);
        require(!change.silence && !change.resume);
        require(!lease.held());
        require(session.called({"acquire", "release"}));
    }
    {
        // A stream that is prepared or runs needs the session in front too,
        // and gives it back when it ends, as in front.
        FakeSession session;
        SessionLease lease(session);
        (void)lease.setMode(BackgroundMode::media, true);
        (void)lease.setMode(BackgroundMode::front, true);
        require(lease.held());
        require(session.called({"acquire"}));
        lease.streamEnded();
        require(!lease.held());
        require(session.called({"acquire", "release"}));
    }
}

void aPausedOutputHoldsNoSessionAndNeverAsksForOne()
{
    FakeSession session;
    SessionLease lease(session);
    require(lease.acquire());
    session.calls.clear();

    auto change = lease.setMode(BackgroundMode::paused, true);
    require(change.silence && !change.resume);
    require(lease.paused());
    require(!lease.held());
    require(session.called({"release"}));

    // A paused lease does not ask the system, whoever asks.
    require(!lease.acquire());
    require(!lease.held());
    require(session.called({"release"}));
    lease.streamEnded();
    // Paused again: nothing changes.
    change = lease.setMode(BackgroundMode::paused, true);
    require(!change.silence && !change.resume);
    require(session.calls.size() == 2);
    session.calls.clear();

    // Leaving the pause asks the output to play again; the session is not
    // taken for it (the output's own start does that), except in media.
    change = lease.setMode(BackgroundMode::front, true);
    require(change.resume && !change.silence);
    require(!lease.held());
    require(session.calls.empty());
    require(lease.acquire());

    lease.release();
    (void)lease.setMode(BackgroundMode::paused, true);
    session.calls.clear();
    change = lease.setMode(BackgroundMode::media, true);
    require(change.resume && !change.silence);
    require(lease.held());
    require(session.called({"acquire"}));
}

void aPausedOutputReleasesASessionAThreadTookForIt()
{
    FakeSession session;
    SessionLease lease(session);
    // A thread that took the session back for the output hands it over.
    lease.adopt();
    require(lease.held());
    (void)lease.setMode(BackgroundMode::paused, true);
    require(!lease.held());
    require(session.called({"release"}));
}

void aGuestThatPlaysPausesAndPlaysAgainInTheMediaMode()
{
    FakeSession session;
    SessionLease lease(session);
    (void)lease.setMode(BackgroundMode::media, false);
    // The guest plays, pauses (the output's standby releases the stream),
    // starts again after a long gap, pauses, and is quiesced.
    require(lease.acquire());
    lease.streamEnded();
    require(lease.acquire());
    lease.streamEnded();
    lease.release();
    require(session.called({"acquire", "acquire", "acquire", "release"}));

    // Without the mode, every release gives the session back, and each start
    // takes it again from the background.
    FakeSession front;
    SessionLease inFront(front);
    require(inFront.acquire());
    inFront.streamEnded();
    require(inFront.acquire());
    inFront.streamEnded();
    inFront.release();
    require(front.called({"acquire", "release", "acquire", "release",
        "release"}));
}

} // namespace

int main()
{
    theBackgroundStartsInFrontAndCountsEverySetting();
    aSettingWakesTheOutputThatRegistered();
    reportsReachTheObserverInOrder();
    replacingTheObserverWaitsForACallInProgress();
    inFrontEveryEndOfAStreamGivesTheSessionBack();
    theMediaModeKeepsTheSessionUntilTheGuestIsQuiesced();
    askingForTheMediaModeAgainClaimsALostSession();
    leavingTheMediaModeGivesTheSessionBackOnlyWithNoStreamLeft();
    aPausedOutputHoldsNoSessionAndNeverAsksForOne();
    aPausedOutputReleasesASessionAThreadTookForIt();
    aGuestThatPlaysPausesAndPlaysAgainInTheMediaMode();
    return EXIT_SUCCESS;
}
