// SPDX-License-Identifier: GPL-2.0-or-later
// What a closed request gate does to a guest's Virtio-GPU commands: the
// production device behind the production transport, on a renderer whose
// fences the test retires, with the gate the runtime closes while the
// application is in the background and the guest keeps running (Andarium's
// Keep media playing).
//
// The gate keeps every request in its ring, whatever the request is, until it
// opens. A guest thread that waits for an answer to one of them (glFinish on
// a fence, the teardown of a rendering context) waits for the return to the
// foreground. Two kinds of row follow:
//
//  - DEFECT rows pin what the gate does today to commands that need no GPU:
//    an empty or sync-only fenced SUBMIT_3D, a context or resource teardown
//    and a query the host answers from its own state get no answer while the
//    gate is closed. A change that answers them at once flips these rows, and
//    says so in the same commit.
//  - PARKS rows hold what must stay true after any such change: a draw and a
//    creation of a resource, which need the host's GPU, are not run and not
//    answered while the gate is closed, and every parked request runs, in the
//    order it was sent, once the gate opens.
//
// The last row is the debug log of what the gate held (`UML_GPU_HELD_REQUEST_LOG`).
#include "fence_holding_gpu.hpp"

#include "request_gate.hpp"

#include <cstdio>
#include <cstdlib>
#include <functional>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace uml::gpu::testing {
namespace {

constexpr std::uint32_t contextId = 3;
constexpr std::uint64_t fenceId = 7;
constexpr std::chrono::milliseconds quietTime {250};

/* A fenced submission with no command in it: what a guest sends to have the
 * host's fence for a context signalled once its earlier work is done (the
 * flush of glFinish on a context that has nothing pending). */
[[nodiscard]] std::vector<std::uint8_t> fencedEmptySubmit(
    std::uint32_t context, std::uint64_t fence)
{
    protocol::GpuSubmit3d submit {};
    submit.header.type = static_cast<std::uint32_t>(GpuCommand::submit3d);
    submit.header.flags = protocol::gpuFlagFence;
    submit.header.fenceId = fence;
    submit.header.contextId = context;
    submit.size = 0;
    const auto bytes = bytesOf(submit);
    return {bytes.begin(), bytes.end()};
}

/* A fenced submission of one Virgl DRAW_VBO command (command 8, twelve
 * words), the work a closed gate must not let through. The renderer here
 * takes any words. */
[[nodiscard]] std::vector<std::uint8_t> fencedDraw(
    std::uint32_t context, std::uint64_t fence)
{
    constexpr std::uint32_t drawVbo = 8;
    constexpr std::uint32_t words = 12;
    protocol::GpuSubmit3d submit {};
    submit.header.type = static_cast<std::uint32_t>(GpuCommand::submit3d);
    submit.header.flags = protocol::gpuFlagFence;
    submit.header.fenceId = fence;
    submit.header.contextId = context;
    submit.size = (1U + words) * sizeof(std::uint32_t);
    std::vector<std::uint8_t> bytes(sizeof(submit) + submit.size);
    std::memcpy(bytes.data(), &submit, sizeof(submit));
    const std::uint32_t header = (words << 16U) | drawVbo;
    std::memcpy(bytes.data() + sizeof(submit), &header, sizeof(header));
    return bytes;
}

[[nodiscard]] std::vector<std::uint8_t> resourceCreate3d(
    std::uint32_t context, std::uint32_t resourceId)
{
    protocol::GpuResourceCreate3d create {};
    create.header.type = static_cast<std::uint32_t>(GpuCommand::resourceCreate3d);
    create.header.contextId = context;
    create.resourceId = resourceId;
    create.target = 2;
    create.format = 1;
    create.bind = 2;
    create.width = 16;
    create.height = 16;
    create.depth = 1;
    create.arraySize = 1;
    const auto bytes = bytesOf(create);
    return {bytes.begin(), bytes.end()};
}

[[nodiscard]] std::vector<std::uint8_t> resourceUnref(std::uint32_t resourceId)
{
    protocol::GpuResourceReference reference {};
    reference.header.type = static_cast<std::uint32_t>(GpuCommand::resourceUnref);
    reference.resourceId = resourceId;
    const auto bytes = bytesOf(reference);
    return {bytes.begin(), bytes.end()};
}

[[nodiscard]] std::vector<std::uint8_t> contextDetachResource(
    std::uint32_t context, std::uint32_t resourceId)
{
    protocol::GpuContextResource detach {};
    detach.header.type = static_cast<std::uint32_t>(GpuCommand::contextDetachResource);
    detach.header.contextId = context;
    detach.resourceId = resourceId;
    const auto bytes = bytesOf(detach);
    return {bytes.begin(), bytes.end()};
}

[[nodiscard]] std::vector<std::uint8_t> capsetInfoQuery(std::uint32_t index)
{
    protocol::GpuGetCapsetInfo query {};
    query.header.type = static_cast<std::uint32_t>(GpuCommand::getCapsetInfo);
    query.capsetIndex = index;
    const auto bytes = bytesOf(query);
    return {bytes.begin(), bytes.end()};
}

/* A connection whose guest created a context while the gate was open, and
 * whose gate is closed now with nothing running. */
struct Held {
    FenceHoldingRenderer& renderer;
    GpuGuest& guest;
    RequestGate& gate;
    int socket;
    /* The commands the guest has sent since it closed the gate. */
    std::size_t sent;
    /* The ring's answers, the context's creation included. */
    std::size_t answered() const { return guest.controlUsed(); }
};

/* A connection whose guest created a context while the gate was open. `body`
 * closes the gate when it wants it closed. */
struct OpenGate {
    FenceHoldingRenderer& renderer;
    GpuGuest& guest;
    RequestGate& gate;
    int socket;
};

void withOpenGate(const std::function<void(OpenGate&)>& body)
{
    FenceHoldingRenderer renderer;
    auto server = makeGpuVhostUserServerOnDependencies(
        std::make_shared<PlainDisplay>(), renderer);
    const auto gate = std::make_shared<RequestGate>();
    server->setRequestGate(gate);
    withServerConnection(*server, [&](int socket) {
        GpuGuest guest(socket, true);
        const auto create = guest.post(contextCreate(contextId));
        guest.kickControl();
        awaitCondition([&] { return guest.controlUsed() == 1; });
        require(guest.responseType(create) == GpuResponse::okNoData);
        OpenGate open {renderer, guest, *gate, socket};
        body(open);
        /* The test ends with the gate open, so that the server stops. */
        gate->release();
    });
}

void withClosedGate(const std::function<void(Held&)>& body)
{
    withOpenGate([&](OpenGate& open) {
        require(open.gate.hold(std::chrono::milliseconds {500}), "the gate did not close");
        open.guest.takeCalls();
        Held held {open.renderer, open.guest, open.gate, open.socket, 0};
        body(held);
    });
}

/* Sends `request` and returns its number. */
std::size_t send(
    Held& held,
    std::span<const std::uint8_t> request,
    std::size_t responseLength = sizeof(protocol::GpuControlHeader))
{
    ++held.sent;
    return held.guest.post(request, responseLength);
}

/* The server has taken everything the guest sent, and has answered nothing:
 * the gate kept it in the ring. */
void requireNoAnswer(const Held& held, const char* what)
{
    held.guest.kickControl();
    settle(held.socket);
    require(!held.guest.called(quietTime.count()), what);
    require(held.answered() == 1, what);
    require(held.renderer.submissions() == 0, what);
    require(held.renderer.contextsDestroyed() == 0, what);
}

/* The gate opens and the parked requests run, each answered once, in the
 * order the guest sent them, the fences of the submissions retiring as the
 * renderer is told. */
void releaseAndRequireAnswersInOrder(Held& held, const std::vector<std::size_t>& numbers)
{
    held.renderer.retireFences();
    held.gate.release();
    awaitCondition([&] { return held.answered() == 1 + numbers.size(); });
    for (std::size_t position = 0; position < numbers.size(); ++position) {
        require(held.guest.controlUsedHead(1 + position) == 2U * numbers[position],
                "the parked requests were answered in another order");
    }
    settle(held.socket);
    require(held.answered() == 1 + numbers.size(), "a parked request was answered twice");
}

/* DEFECT: a fenced SUBMIT_3D with no commands in it asks the host for
 * nothing but the fence. While the gate is closed it gets no answer, so the
 * guest thread that waits for the fence waits for the foreground. */
void defectAnEmptyFencedSubmitGetsNoAnswerWhileHeld()
{
    withClosedGate([](Held& held) {
        const auto submit = send(held, fencedEmptySubmit(contextId, fenceId));
        requireNoAnswer(held,
            "DEFECT row: an empty fenced SUBMIT_3D was answered while the gate was closed");
        releaseAndRequireAnswersInOrder(held, {submit});
        const auto answer = held.guest.responseTo(submit);
        require(answer.type == static_cast<std::uint32_t>(GpuResponse::okNoData) &&
                    (answer.flags & protocol::gpuFlagFence) != 0 && answer.fenceId == fenceId,
                "the parked submission's answer is not its fence's");
        require(held.renderer.submissions() == 1);
    });
}

/* DEFECT: the same for a fenced SUBMIT_3D of one command that makes the host
 * do nothing (a NOP word), which a guest sends to order its fence after a
 * context's earlier commands. */
void defectASyncOnlyFencedSubmitGetsNoAnswerWhileHeld()
{
    withClosedGate([](Held& held) {
        const auto submit = send(held, fencedSubmit(contextId, fenceId));
        requireNoAnswer(held,
            "DEFECT row: a sync-only fenced SUBMIT_3D was answered while the gate was closed");
        releaseAndRequireAnswersInOrder(held, {submit});
        require(held.guest.responseTo(submit).fenceId == fenceId);
    });
}

/* DEFECT: a context's teardown, which asks the host for nothing but to forget
 * the context, and the unbinding and release of a resource, get no answer
 * while the gate is closed: the thread that destroyed a rendering context
 * waits for the foreground. */
void defectATeardownGetsNoAnswerWhileHeld()
{
    withClosedGate([](Held& held) {
        const auto detach = send(held, contextDetachResource(contextId, 9));
        const auto unref = send(held, resourceUnref(9));
        const auto destroy = send(held, contextDestroy(contextId));
        requireNoAnswer(held,
            "DEFECT row: a teardown command was answered while the gate was closed");
        releaseAndRequireAnswersInOrder(held, {detach, unref, destroy});
        require(held.renderer.contextsDestroyed() == 1,
                "the parked context destroy did not run once the gate opened");
        require(held.guest.responseType(destroy) == GpuResponse::okNoData);
    });
}

/* DEFECT (part of the proposal, not agreed): a query the host answers from
 * its own state, with no GPU work, also waits. */
void defectAPureQueryGetsNoAnswerWhileHeld()
{
    withClosedGate([](Held& held) {
        constexpr std::size_t room = sizeof(protocol::GpuCapsetInfo);
        const auto first = send(held, capsetInfoQuery(0), room);
        const auto second = send(held, capsetInfoQuery(0), room);
        requireNoAnswer(held,
            "DEFECT row: a query was answered while the gate was closed");
        releaseAndRequireAnswersInOrder(held, {first, second});
        require(held.guest.responseType(first) == GpuResponse::okCapsetInfo);
    });
}

/* PARKS: a draw is not run and not answered while the gate is closed, and
 * runs once it opens. This holds after any change to what a closed gate
 * answers. */
void parksADrawWhileHeld()
{
    withClosedGate([](Held& held) {
        const auto draw = send(held, fencedDraw(contextId, fenceId));
        requireNoAnswer(held, "PARKS row: a draw ran or was answered while the gate was closed");
        releaseAndRequireAnswersInOrder(held, {draw});
        require(held.renderer.submissions() == 1);
        require(held.guest.responseTo(draw).fenceId == fenceId);
    });
}

/* PARKS: the creation of a resource is not run and not answered while the
 * gate is closed. */
void parksAResourceCreationWhileHeld()
{
    withClosedGate([](Held& held) {
        const auto create = send(held, resourceCreate3d(contextId, 11));
        requireNoAnswer(held,
            "PARKS row: a resource creation ran or was answered while the gate was closed");
        releaseAndRequireAnswersInOrder(held, {create});
    });
}

/* PARKS: a draw, a sync-only submission and a teardown sent in that order
 * keep their order across the hold: the gate opens and each runs after the
 * one before it, the context still there for the submission, and the
 * teardown last. */
void parkedCommandsRunInTheOrderTheyWereSent()
{
    withClosedGate([](Held& held) {
        const auto create = send(held, resourceCreate3d(contextId, 11));
        const auto draw = send(held, fencedDraw(contextId, fenceId));
        const auto sync = send(held, fencedEmptySubmit(contextId, fenceId + 1));
        const auto destroy = send(held, contextDestroy(contextId));
        requireNoAnswer(held, "PARKS row: a request was answered while the gate was closed");
        releaseAndRequireAnswersInOrder(held, {create, draw, sync, destroy});
        require(held.renderer.submissions() == 2 && held.renderer.contextsDestroyed() == 1);
        require(held.guest.responseType(destroy) == GpuResponse::okNoData,
                "the teardown did not find its context once the gate opened");
    });
}

/* The device's own work is held with the guest's requests: the trim of idle
 * contexts, which flushes the host's GL, does not run while the gate is
 * closed, and runs once it opens.
 * Mutant: the server polls the device's event source while the gate is held. */
void theIdleTrimWaitsForTheGate()
{
    withOpenGate([](OpenGate& open) {
        open.renderer.setIdleTrimDelay(std::chrono::milliseconds {300});
        /* The timer is armed by the next command's answer. */
        const auto unref = open.guest.post(resourceUnref(9));
        open.guest.kickControl();
        awaitCondition([&] { return open.guest.controlUsed() == 2; });
        require(open.gate.hold(std::chrono::milliseconds {500}));
        const auto calls = open.renderer.rendererCalls();
        std::this_thread::sleep_for(std::chrono::milliseconds {1200});
        require(open.renderer.idleTrims() == 0 && open.renderer.rendererCalls() == calls,
                "the idle trim ran while the gate was closed");
        (void)unref;
        open.gate.release();
        awaitCondition([&] { return open.renderer.idleTrims() >= 1; });
    });
}

/* The poll of the host's fences is the same: a command the host still runs
 * when the gate closes is not polled for its fence until the gate opens, and
 * then it is answered.
 * Mutant: as above. */
void theFencePollWaitsForTheGate()
{
    withOpenGate([](OpenGate& open) {
        const auto draw = open.guest.post(fencedDraw(contextId, fenceId));
        open.guest.kickControl();
        awaitCondition([&] { return open.renderer.submissions() == 1; });
        settle(open.socket);
        require(open.gate.hold(std::chrono::milliseconds {500}));
        open.guest.takeCalls();
        const auto calls = open.renderer.rendererCalls();
        open.renderer.retireFences();
        std::this_thread::sleep_for(std::chrono::milliseconds {800});
        require(open.guest.controlUsed() == 1 && open.renderer.rendererCalls() == calls,
                "the fence was polled while the gate was closed");
        open.gate.release();
        awaitCondition([&] { return open.guest.controlUsed() == 2; });
        require(open.guest.responseTo(draw).fenceId == fenceId);
    });
}

/* What the debug log says when the gate opens: the queued commands, in the
 * order they will run, with the fence flag and the first word of a
 * submission, and runs of the same described once. */
void theDebugLogNamesTheHeldCommands()
{
    std::fflush(stdout);
    char path[] = "/tmp/uml-held-gate-log.XXXXXX";
    const int file = ::mkstemp(path);
    require(file >= 0);
    const int savedOutput = ::dup(STDOUT_FILENO);
    require(savedOutput >= 0);
    require(::dup2(file, STDOUT_FILENO) >= 0);
    std::string text;
    try {
        withClosedGate([&](Held& held) {
            (void)send(held, fencedDraw(contextId, fenceId));
            (void)send(held, fencedEmptySubmit(contextId, fenceId + 1));
            (void)send(held, fencedEmptySubmit(contextId, fenceId + 2));
            (void)send(held, resourceCreate3d(contextId, 11));
            (void)send(held, contextDestroy(contextId));
            requireNoAnswer(held, "the log row's requests were answered while held");
            held.renderer.retireFences();
            held.gate.release();
            awaitCondition([&] { return held.answered() == 6; });
        });
    } catch (...) {
        std::fflush(stdout);
        (void)::dup2(savedOutput, STDOUT_FILENO);
        (void)::close(savedOutput);
        (void)::close(file);
        (void)::unlink(path);
        throw;
    }
    std::fflush(stdout);
    (void)::dup2(savedOutput, STDOUT_FILENO);
    (void)::close(savedOutput);
    char buffer[8192] {};
    const auto size = ::pread(file, buffer, sizeof(buffer) - 1, 0);
    (void)::close(file);
    (void)::unlink(path);
    require(size > 0, "nothing was logged");
    text.assign(buffer, static_cast<std::size_t>(size));
    const auto expected =
        "queue 0, 5 waiting, in order: "
        "SUBMIT_3D ctx=3 fence size=52 first=cmd8/len12 cmds=8; "
        "SUBMIT_3D ctx=3 fence size=0 x2; "
        "RESOURCE_CREATE_3D ctx=3; "
        "CTX_DESTROY ctx=3";
    require(text.find(expected) != std::string::npos, "the log of the held commands is not as expected: " + text);
    require(text.find("request gate opened with 5 request(s) waiting") != std::string::npos,
            "the opening line is missing: " + text);
    /* What arrived while the gate held, as it arrived. */
    require(text.find("request gate held: queue 0, 5 parked now, 5 new: ") != std::string::npos,
            "the line of the parked requests is missing: " + text);
}

} // namespace
} // namespace uml::gpu::testing

int main(int argc, char** argv)
{
    using namespace uml::gpu::testing;
    /* Read once, when the first gate opens: set before any row runs. */
    ::setenv("UML_GPU_HELD_REQUEST_LOG", "1", 1);
    struct Case {
        std::string name;
        std::function<void()> run;
    };
    const std::vector<Case> cases {
        {"defect-empty-fenced-submit", defectAnEmptyFencedSubmitGetsNoAnswerWhileHeld},
        {"defect-sync-only-fenced-submit", defectASyncOnlyFencedSubmitGetsNoAnswerWhileHeld},
        {"defect-teardown", defectATeardownGetsNoAnswerWhileHeld},
        {"defect-pure-query", defectAPureQueryGetsNoAnswerWhileHeld},
        {"parks-draw", parksADrawWhileHeld},
        {"parks-resource-creation", parksAResourceCreationWhileHeld},
        {"parked-order", parkedCommandsRunInTheOrderTheyWereSent},
        {"idle-trim-waits", theIdleTrimWaitsForTheGate},
        {"fence-poll-waits", theFencePollWaitsForTheGate},
        {"debug-log", theDebugLogNamesTheHeldCommands},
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
    std::puts("gpu held gate ok");
    return 0;
}
