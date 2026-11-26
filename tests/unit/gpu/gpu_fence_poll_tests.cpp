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
        renderer.retireFences();
        awaitCondition([&] { return guest.controlUsed() == created + 1; });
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
