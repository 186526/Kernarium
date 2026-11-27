// SPDX-License-Identifier: GPL-2.0-or-later
// How the device polls the fences it holds for a guest. The production
// Virtio-GPU device behind the production transport, on a renderer whose
// fences the test retires and whose polls it records: the poll timer starts
// once the fence is held and not before the host has run the command, backs
// off while the fence stays busy, and polls the Virgl renderer once for all
// of its contexts.
#include "deferred_fences.hpp"
#include "fence_holding_gpu.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdio>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <thread>
#include <vector>

namespace uml::gpu::testing {
namespace {

using Clock = FenceHoldingRenderer::Clock;
using Microseconds = std::chrono::duration<double, std::micro>;

/* A poll waits at least its interval, less what the clocks of the timer and
 * of the test may disagree by. */
constexpr double timerTolerance = 0.9;

/* Runs `body` on a connection to the device with a renderer that holds every
 * fence, once the guest has created the contexts: Virgl for those named in
 * `virglContexts`, Venus for those in `venusContexts`. */
void withContexts(
    std::span<const std::uint32_t> virglContexts,
    std::span<const std::uint32_t> venusContexts,
    const std::function<void(
        FenceHoldingRenderer&, GpuGuest&, std::uint32_t)>& body)
{
    FenceHoldingRenderer renderer;
    auto server = makeGpuVhostUserServerOnDependencies(
        std::make_shared<PlainDisplay>(), renderer);
    std::optional<GpuGuest> guest;
    withServerConnection(*server, [&](int socket) {
        guest.emplace(socket, true);
        std::uint16_t created = 0;
        for (const auto context : virglContexts) {
            (void)guest->post(contextCreate(context));
            ++created;
        }
        for (const auto context : venusContexts) {
            (void)guest->post(contextCreate(context, protocol::venusCapsetId));
            ++created;
        }
        guest->kickControl();
        awaitCondition([&] { return guest->controlUsed() == created; });
        body(renderer, *guest, created);
    });
}

/* A guest whose submission takes 3 ms of host time before the device holds
 * its fence has not started waiting for the fence until then. The poll for it
 * starts when the fence is held: it never comes sooner than its first
 * interval after that. */
void thePollStartsOnceTheFenceIsHeld()
{
    const std::array<std::uint32_t, 1> virgl {3};
    withContexts(virgl, {}, [](auto& renderer, auto& guest, auto created) {
        renderer.setSubmitDelay(std::chrono::milliseconds {3});
        (void)guest.post(fencedSubmit(3, 7));
        guest.kickControl();
        awaitCondition([&] { return !renderer.polls().empty(); });
        const auto firstPoll = renderer.polls().front().when;
        const auto held = renderer.lastFenceCreated();
        const auto wait =
            std::chrono::duration_cast<Microseconds>(firstPoll - held);
        require(wait.count() >= fencePollSchedule.front() * timerTolerance,
                "the first poll came before the fence's first interval had "
                "passed: the timer ran while the host was still encoding "
                "the command");
        /* The one arm is the one the held fence made: an arm before the
         * command would have been the second. */
        require(renderer.polls().front().armsBefore == 1,
                "the timer was armed other than once for the first fence");
        renderer.retireFences();
        awaitCondition([&] { return guest.controlUsed() == created + 1; });
    });
}

/* A submission that holds nothing and leaves the renderer no work has no
 * poll to start. */
void anIdleSubmitArmsNothing()
{
    const std::array<std::uint32_t, 1> virgl {3};
    withContexts(virgl, {}, [](auto& renderer, auto& guest, auto created) {
        (void)guest.post(unfencedSubmit(3));
        guest.kickControl();
        awaitCondition([&] { return guest.controlUsed() == created + 1; });
        settle(guest.socket());
        require(renderer.arms().empty(),
                "a submission that held nothing armed the fence timer");
    });
}

/* While the fence stays busy each poll waits longer than the one before, up
 * to a millisecond, and the polls of a long fence are a few dozen in the time
 * that a fixed interval of 100 us polls 300 times. */
void theIntervalBacksOffWhileTheFenceStaysBusy()
{
    const std::array<std::uint32_t, 1> virgl {3};
    withContexts(virgl, {}, [](auto& renderer, auto& guest, auto created) {
        (void)guest.post(fencedSubmit(3, 7));
        guest.kickControl();
        awaitCondition([&] { return renderer.polls().size() >= 8; });
        const auto polls = renderer.polls();
        for (std::size_t index = 1; index < polls.size(); ++index) {
            const auto gap = std::chrono::duration_cast<Microseconds>(
                polls[index].when - polls[index - 1].when);
            const auto interval =
                fencePollSchedule[std::min(index, fencePollSchedule.size() - 1)];
            require(gap.count() >= interval * timerTolerance,
                    "a poll came sooner than the interval that follows the "
                    "polls before it");
        }
        /* The window is counted from the first poll: every poll after it
         * waited at least as long as the schedule says, so at most this many
         * fit, whatever the host does meanwhile. */
        const auto window = std::chrono::milliseconds {30};
        std::this_thread::sleep_for(window);
        const auto first = renderer.polls().front().when;
        std::size_t inWindow = 0;
        for (const auto& poll : renderer.polls()) {
            if (poll.when - first <= window)
                ++inWindow;
        }
        require(inWindow <= 36,
                "a busy fence was polled as often as a fixed 100 us interval "
                "would");
        renderer.retireFences();
        awaitCondition([&] { return guest.controlUsed() == created + 1; });
    });
}

/* Two Virgl contexts and a Venus one hold a fence each. A Virgl poll retires
 * the fences of every Virgl context, so the tick polls one of them, and the
 * Venus context, whose fences retire only when it is polled, as well. */
void aVirglPollServesEveryVirglContext()
{
    const std::array<std::uint32_t, 2> virgl {3, 4};
    const std::array<std::uint32_t, 1> venus {5};
    withContexts(virgl, venus, [](auto& renderer, auto& guest, auto created) {
        (void)guest.post(fencedSubmit(3, 7));
        (void)guest.post(fencedSubmit(4, 8));
        (void)guest.post(fencedSubmit(5, 9));
        guest.kickControl();
        awaitCondition([&] { return renderer.fencesCreated() == 3; });
        /* The timer's ticks run on the thread that holds the commands, so a
         * tick is wholly before the last fence is held or wholly after. */
        const auto lastHeld = renderer.lastFenceCreated();
        awaitCondition([&] {
            std::size_t after = 0;
            for (const auto& poll : renderer.polls()) {
                if (poll.when > lastHeld)
                    ++after;
            }
            return after >= 6;
        });
        const auto polls = renderer.polls();
        std::size_t ticks = 0;
        for (const auto& poll : polls) {
            if (poll.when <= lastHeld)
                continue;
            require(poll.contextId == (ticks % 2 == 0 ? 3U : 5U),
                    "a tick did not poll one Virgl context and the Venus "
                    "context, in that order");
            ++ticks;
        }
        renderer.retireFences();
        awaitCondition([&] { return guest.controlUsed() == created + 3; });
    });
}

/* The schedule's step after the cap's: the fence poll has backed off to the
 * longest interval after this many arms (the first, and one per busy poll). */
constexpr std::size_t armsAtTheCap = fencePollSchedule.size();

/* How many arms of the first fence's poll have run, and a command arrives
 * while it waits at the longest interval: `command` is posted on the device's
 * thread, right after the arm that is the cap's. */
template <typename Command>
void aCommandArrivesWhileThePollIsAtTheCap(Command command)
{
    const std::array<std::uint32_t, 2> virgl {3, 4};
    withContexts(virgl, {}, [&](auto& renderer, auto& guest, auto created) {
        std::atomic_bool posted {};
        renderer.onArm([&](std::size_t armed) {
            if (armed != armsAtTheCap || posted.exchange(true))
                return;
            (void)guest.post(command());
            guest.kickControl();
        });
        (void)guest.post(fencedSubmit(3, 7));
        guest.kickControl();
        awaitCondition([&] { return renderer.arms().size() > armsAtTheCap + 2; });
        const auto arms = renderer.arms();
        require(arms[armsAtTheCap - 1].microseconds == fencePollSchedule.back(),
                "the poll was not at its longest interval");
        /* The next arm is the command's, which started the intervals over
         * and brought the tick forward to the first of them; the one after,
         * the first poll's, backs off from there. A host that stalled until
         * the tick was due before it ran the command left nothing to bring
         * forward, but even then the intervals start over. */
        require(arms[armsAtTheCap].microseconds < fencePollSchedule.back(),
                "a command that handed the host work left the poll at its "
                "longest interval");
        const auto ran = std::chrono::duration_cast<Microseconds>(
            renderer.submitTimes().back() - arms[armsAtTheCap - 1].when);
        if (ran.count() < fencePollSchedule.back() * 0.5) {
            require(arms[armsAtTheCap].microseconds ==
                        fencePollSchedule.front(),
                    "the tick was not brought forward to the first interval");
            require(arms[armsAtTheCap + 1].microseconds ==
                        fencePollSchedule[1],
                    "the intervals did not start over from the first");
        }
        renderer.retireFences();
        awaitCondition([&] { return guest.controlUsed() == created + 2; });
    });
}

/* A submission that carries no fence still hands the host work, and the held
 * fence may be waiting for it. */
void anUnfencedSubmitStartsThePollOver()
{
    aCommandArrivesWhileThePollIsAtTheCap(
        [] { return unfencedSubmit(4); });
}

/* A fence held while another waits reuses the timer that is running, which
 * is brought forward to the first interval, not left to its own. */
void aFenceHeldWhileAnotherWaitsStartsThePollOver()
{
    aCommandArrivesWhileThePollIsAtTheCap(
        [] { return fencedSubmit(4, 8); });
}

/* Fence B becomes ready just after a look at it, while the poll is at its
 * longest interval, and about a third of a millisecond later a command of
 * another context arrives that takes five milliseconds of host time. B was
 * ready first, so it is on the used ring first: the device looks at B before
 * it runs the command, as the tick that the command delays would have. */
void aReadyFenceIsPublishedBeforeALongCommand()
{
    const std::array<std::uint32_t, 2> virgl {3, 4};
    withContexts(virgl, {}, [](auto& renderer, auto& guest, auto created) {
        std::atomic<std::size_t> commandNumber {~std::size_t {}};
        std::atomic_bool posted {};
        renderer.onBusyRead([&](std::uint32_t contextId, unsigned reads) {
            if (contextId != 3 || reads != armsAtTheCap - 1 ||
                posted.exchange(true)) {
                return;
            }
            /* B is ready from the next look, and the next tick is a
             * millisecond away. The look the command finds due is the one
             * the first interval after this one allows. */
            renderer.retireContext(3);
            std::this_thread::sleep_for(std::chrono::microseconds {300});
            renderer.setSubmitDelay(std::chrono::milliseconds {5});
            commandNumber = guest.post(unfencedSubmit(4));
            guest.kickControl();
        });
        const auto fenced = guest.post(fencedSubmit(3, 7));
        guest.kickControl();
        awaitCondition([&] { return guest.controlUsed() == created + 2; });
        require(guest.controlUsedHead(created) == 2U * fenced,
                "the fence that was ready came after the long command");
        require(guest.controlUsedHead(created + 1U) ==
                    2U * commandNumber.load(),
                "the long command did not complete second");
    });
}

/* The look before a command must not wait for the guest. Fence 1 is held on
 * context 3 and fence 2 on context 4; one of them is ready at the look, the
 * other becomes ready during the command that follows; and the guest does
 * not read its interrupt descriptor, so a notification written then would
 * wait. The command must start without the guest reading anything, and when
 * it does read, every fence completes once. */
void theLookBeforeACommandDoesNotWaitForTheGuest(bool firstIsReady)
{
    const std::array<std::uint32_t, 3> virgl {3, 4, 5};
    withContexts(virgl, {}, [&](auto& renderer, auto& guest, auto created) {
        const std::uint32_t readyContext = firstIsReady ? 3U : 4U;
        const std::uint32_t laterContext = firstIsReady ? 4U : 3U;
        std::atomic<std::size_t> commandNumber {~std::size_t {}};
        std::atomic_bool posted {};
        renderer.onBusyRead([&](std::uint32_t contextId, unsigned reads) {
            if (contextId != readyContext || reads != armsAtTheCap - 1 ||
                posted.exchange(true)) {
                return;
            }
            /* The fence is ready from the next look, the guest's interrupt
             * descriptor is full, and the command that arrives a third of a
             * millisecond later takes three milliseconds of host time. */
            renderer.retireContext(readyContext);
            guest.fillControlCalls();
            std::this_thread::sleep_for(std::chrono::microseconds {300});
            renderer.setSubmitDelay(std::chrono::milliseconds {3});
            commandNumber = guest.post(fencedSubmit(5, 9));
            guest.kickControl();
        });
        const auto first = guest.post(fencedSubmit(3, 7));
        const auto second = guest.post(fencedSubmit(4, 8));
        guest.kickControl();
        awaitCondition([&] { return posted.load(); });

        /* The command runs without the guest reading its descriptor. */
        const auto deadline = Clock::now() + std::chrono::milliseconds {200};
        while (renderer.submitTimes().size() < 3 && Clock::now() < deadline)
            std::this_thread::sleep_for(std::chrono::microseconds {100});
        const bool started = renderer.submitTimes().size() >= 3;
        const auto startedAt = started ? renderer.submitTimes()[2] : Clock::now();
        /* The other fence is ready while the command runs. */
        renderer.retireContext(laterContext);
        const auto drainedAt = Clock::now();
        guest.drainControlCalls();
        require(started && startedAt < drainedAt,
                "the look before a command waited for the guest to read its "
                "interrupt descriptor");

        /* Nothing is lost, and nothing is answered twice. */
        renderer.retireFences();
        awaitCondition([&] { return guest.controlUsed() == created + 3; });
        std::vector<std::uint32_t> heads;
        for (std::size_t entry = created; entry < created + 3U; ++entry)
            heads.push_back(guest.controlUsedHead(entry));
        std::sort(heads.begin(), heads.end());
        std::vector<std::uint32_t> expected {
            static_cast<std::uint32_t>(2U * first),
            static_cast<std::uint32_t>(2U * second),
            static_cast<std::uint32_t>(2U * commandNumber.load())};
        std::sort(expected.begin(), expected.end());
        require(heads == expected,
                "a held command did not complete exactly once");
        require(guest.called(500),
                "the guest was not notified once it read its descriptor");
    });
}

void aReadyFenceDoesNotWaitForTheGuestsDescriptor()
{
    theLookBeforeACommandDoesNotWaitForTheGuest(true);
}

void aLaterFenceDoesNotWaitForTheGuestsDescriptor()
{
    theLookBeforeACommandDoesNotWaitForTheGuest(false);
}

} // namespace
} // namespace uml::gpu::testing

int main(int argc, char** argv)
{
    using namespace uml::gpu::testing;
    struct Case {
        std::string name;
        std::function<void()> run;
    };
    const std::vector<Case> cases {
        {"first-poll-after-the-fence-is-held", thePollStartsOnceTheFenceIsHeld},
        {"backoff-while-busy", theIntervalBacksOffWhileTheFenceStaysBusy},
        {"one-virgl-poll-per-tick", aVirglPollServesEveryVirglContext},
        {"idle-submit-arms-nothing", anIdleSubmitArmsNothing},
        {"unfenced-submit-starts-over", anUnfencedSubmitStartsThePollOver},
        {"held-fence-starts-over", aFenceHeldWhileAnotherWaitsStartsThePollOver},
        {"ready-fence-before-long-command", aReadyFenceIsPublishedBeforeALongCommand},
        {"look-does-not-wait-first-ready", aReadyFenceDoesNotWaitForTheGuestsDescriptor},
        {"look-does-not-wait-second-ready", aLaterFenceDoesNotWaitForTheGuestsDescriptor},
    };
    try {
        for (const auto& test : cases) {
            if (argc > 1 && std::string {argv[1]} != test.name)
                continue;
            test.run();
        }
    } catch (const std::exception& error) {
        std::fprintf(stderr, "%s\n", error.what());
        return 1;
    }
    std::puts("gpu fence poll ok");
    return 0;
}
