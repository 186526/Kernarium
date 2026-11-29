// SPDX-License-Identifier: GPL-2.0-or-later
// What a closed request gate does to a guest's Virtio-GPU commands: the
// production device behind the production transport, on a renderer whose
// fences the test retires, with the gate the runtime closes while the
// application is in the background and the guest keeps running (Andarium's
// Keep media playing).
//
// A guest thread that waits for the answer to a command (glFinish on a fence,
// the teardown of a rendering context) waits for the return to the foreground
// unless the device answers while the gate is closed, so a command that needs
// nothing of the host's GPU is answered at once, and what the host would have
// done for it runs when the gate opens (the spool, virtio_gpu_held_spool_tests.cpp
// for what it keeps). What needs the host's GPU or its data stays in its ring.
// Every row counts what the renderer was asked while the gate was closed: it
// is nothing.
//
// The last rows are the device's own work, which the gate holds as it holds
// the guest's requests, and the debug log of what the gate held
// (`UML_GPU_HELD_REQUEST_LOG`).
#include "held_gate_support.hpp"

#include <cstdio>
#include <cstdlib>
#include <functional>
#include <string>
#include <thread>

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace uml::gpu::testing {
namespace {

using Events = std::vector<std::string>;

const HeldSetup creationsSucceed {
    .renderer = [](FenceHoldingRenderer& renderer) { renderer.setCreationsSucceed(true); },
    .beforeHold = {},
};

/* A fenced SUBMIT_3D with no commands in it asks the host for nothing but the
 * fence. It is answered while the gate is closed, with its fence, so that the
 * guest thread that waits for the fence goes on; the submission runs when the
 * gate opens, without the fence, which the guest has had.
 * Mutant: the device does not answer while held (the server's held branch
 * calls no device hook). */
void anEmptyFencedSubmitIsAnsweredWhileHeld()
{
    withClosedGate([](Held& held) {
        const auto submit = send(held, fencedEmptySubmit(heldContextId, heldFenceId));
        requireAnsweredWithoutTheGpu(held, 1,
            "an empty fenced SUBMIT_3D was not answered while the gate was closed");
        const auto answer = held.guest.responseTo(submit);
        require(answer.type == static_cast<std::uint32_t>(GpuResponse::okNoData) &&
                    (answer.flags & protocol::gpuFlagFence) != 0 && answer.fenceId == heldFenceId,
                "the answer is not the submission's fence's");
        require(held.renderer.submissions() == 0 && held.renderer.fencesCreated() == 0);
        held.gate.release();
        awaitCondition([&] { return held.renderer.submissions() == 1; });
        settle(held.socket);
        require(held.answered() == 1, "the submission was answered again when it ran");
        require(held.renderer.fencesCreated() == 0,
                "the submission that ran carried the fence the guest had already been answered");
        require(held.events() == Events {"submit 3"});
    });
}

/* The same for a fenced SUBMIT_3D of one command that makes the host do
 * nothing (a NOP word), which a guest sends to order its fence after a
 * context's earlier commands. */
void aSyncOnlyFencedSubmitIsAnsweredWhileHeld()
{
    withClosedGate([](Held& held) {
        const auto submit = send(held, fencedSubmit(heldContextId, heldFenceId));
        requireAnsweredWithoutTheGpu(held, 1,
            "a sync-only fenced SUBMIT_3D was not answered while the gate was closed");
        require(held.guest.responseTo(submit).fenceId == heldFenceId);
        held.gate.release();
        awaitCondition([&] { return held.renderer.submissions() == 1; });
        require(held.renderer.fencesCreated() == 0);
    });
}

/* The teardown of a context's resource and of the context are answered while
 * the gate is closed, and run in the order they were sent when it opens: the
 * thread that destroyed a rendering context does not wait for the
 * foreground. */
void aTeardownIsAnsweredWhileHeld()
{
    HeldSetup setup = creationsSucceed;
    setup.beforeHold = [](OpenGate& open) {
        (void)sendOpen(open, resourceCreate3d(heldContextId, 9));
        (void)sendOpen(open, contextAttachResource(heldContextId, 9));
    };
    withClosedGate([](Held& held) {
        const auto detach = send(held, contextDetachResource(heldContextId, 9));
        const auto unref = send(held, resourceUnref(9));
        const auto destroy = send(held, contextDestroy(heldContextId));
        requireAnsweredWithoutTheGpu(held, 3,
            "a teardown command was not answered while the gate was closed");
        requireAnswersInOrder(held, {detach, unref, destroy});
        for (const auto number : {detach, unref, destroy})
            require(held.guest.responseType(number) == GpuResponse::okNoData);
        require(held.renderer.contextsDestroyed() == 0);
        held.gate.release();
        awaitCondition([&] { return held.renderer.contextsDestroyed() == 1; });
        settle(held.socket);
        require(held.answered() == 3, "a teardown command was answered again when it ran");
        require((held.events() == Events {"detachResource 3 9", "unref 9", "destroyContext 3"}),
                "the teardown did not run in the order it was sent");
    }, setup);
}

/* A request the device leaves in its ring keeps the ones behind it, which it
 * could answer, in order: the transfer waits, and the creation of a resource,
 * a draw, a sync and a teardown sent after it wait with it, and all run, in
 * the order they were sent, when the gate opens, the context still there for
 * the submissions and the teardown last. */
void aWaitingRequestKeepsTheOnesBehindItInOrder()
{
    withClosedGate([](Held& held) {
        const auto transfer = send(held, transferHost3d(GpuCommand::transferToHost3d, heldContextId, 11));
        const auto create = send(held, resourceCreate3d(heldContextId, 11));
        const auto draw = send(held, fencedDraw(heldContextId, heldFenceId));
        const auto sync = send(held, fencedEmptySubmit(heldContextId, heldFenceId + 1));
        const auto destroy = send(held, contextDestroy(heldContextId));
        requireNoAnswer(held, "a request was answered while an earlier one waited");
        releaseAndRequireAnswersInOrder(held, {transfer, create, draw, sync, destroy});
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
        (void)sendOpen(open, resourceUnref(9));
        require(open.gate.hold(std::chrono::milliseconds {500}));
        const auto calls = open.renderer.rendererCalls();
        std::this_thread::sleep_for(std::chrono::milliseconds {1200});
        require(open.renderer.idleTrims() == 0 && open.renderer.rendererCalls() == calls,
                "the idle trim ran while the gate was closed");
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
        const auto draw = open.guest.post(fencedDraw(heldContextId, heldFenceId));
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
        require(open.guest.responseTo(draw).fenceId == heldFenceId);
    });
}

/* The evaluation of the memory report, which reads the host's memory figures
 * and frees what its drivers cache, is held too: a guest that subscribed to
 * the report is not evaluated while the gate is closed, and is once it opens.
 * Mutant: as above. */
void theMemoryEvaluationWaitsForTheGate()
{
    HeldSetup setup;
    setup.renderer = [](FenceHoldingRenderer& renderer) { renderer.offerDeviceMemory(true); };
    withOpenGate([](OpenGate& open) {
        /* The subscription's first reading arms the evaluation. */
        auto query = memoryQuery();
        virtio_gpu_uml_get_memory wire {};
        std::memcpy(&wire, query.data(), sizeof(wire));
        wire.flags = VIRTIO_GPU_UML_MEMORY_SUBSCRIBE;
        std::memcpy(query.data(), &wire, sizeof(wire));
        (void)sendOpen(open, query, sizeof(virtio_gpu_uml_memory));
        require(open.gate.hold(std::chrono::milliseconds {500}));
        /* A change of the graphics memory wakes the evaluation, on the thread
         * that made it. */
        open.renderer.graphicsLedger().notify();
        const auto reads = open.renderer.deviceMemoryReads();
        std::this_thread::sleep_for(std::chrono::milliseconds {800});
        require(open.renderer.deviceMemoryReads() == reads,
                "the memory report was evaluated while the gate was closed");
        open.gate.release();
        awaitCondition([&] { return open.renderer.deviceMemoryReads() > reads; });
    }, setup);
}

/* What the debug log says when the gate opens: the queued commands, in the
 * order they will run, with the fence flag and the first word of a
 * submission, and runs of the same described once; and the line of what the
 * hold did. */
void theDebugLogNamesTheHeldCommands()
{
    const auto text = captureStdout([] {
        withClosedGate([&](Held& held) {
            (void)send(held, transferHost3d(GpuCommand::transferFromHost3d, heldContextId, 11));
            (void)send(held, fencedDraw(heldContextId, heldFenceId));
            (void)send(held, fencedEmptySubmit(heldContextId, heldFenceId + 1));
            (void)send(held, fencedEmptySubmit(heldContextId, heldFenceId + 2));
            (void)send(held, resourceCreate3d(heldContextId, 11));
            (void)send(held, contextDestroy(heldContextId));
            requireNoAnswer(held, "the log row's requests were answered while held");
            held.renderer.retireFences();
            held.gate.release();
            awaitCondition([&] { return held.answered() == 6; });
        });
    });
    const auto expected =
        "queue 0, 6 waiting, in order: "
        "TRANSFER_FROM_HOST_3D ctx=3; "
        "SUBMIT_3D ctx=3 fence size=52 first=cmd8/len12 cmds=8; "
        "SUBMIT_3D ctx=3 fence size=0 x2; "
        "RESOURCE_CREATE_3D ctx=3; "
        "CTX_DESTROY ctx=3";
    require(text.find(expected) != std::string::npos, "the log of the held commands is not as expected: " + text);
    require(text.find("request gate opened with 6 request(s) waiting") != std::string::npos,
            "the opening line is missing: " + text);
    /* What arrived while the gate held, as it arrived. */
    require(text.find("request gate held: queue 0, 6 parked now, 6 new: ") != std::string::npos,
            "the line of the parked requests is missing: " + text);
    /* The line of what the hold did, with the first request that waited. */
    require(text.find("held requests: waited=6 answered=0 spooled=0 peak_entries=0 peak_bytes=0 "
                      "first_parked=TRANSFER_FROM_HOST_3D ctx=3") != std::string::npos,
            "the line of what the hold did is missing: " + text);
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
        {"answers-empty-fenced-submit", anEmptyFencedSubmitIsAnsweredWhileHeld},
        {"answers-sync-only-fenced-submit", aSyncOnlyFencedSubmitIsAnsweredWhileHeld},
        {"answers-teardown", aTeardownIsAnsweredWhileHeld},
        {"waiting-request-keeps-order", aWaitingRequestKeepsTheOnesBehindItInOrder},
        {"idle-trim-waits", theIdleTrimWaitsForTheGate},
        {"fence-poll-waits", theFencePollWaitsForTheGate},
        {"memory-evaluation-waits", theMemoryEvaluationWaitsForTheGate},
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
