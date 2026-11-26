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
