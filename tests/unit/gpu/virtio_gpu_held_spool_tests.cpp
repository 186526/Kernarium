// SPDX-License-Identifier: GPL-2.0-or-later
// What the device keeps while the request gate is closed and runs when it
// opens (VirtioGpuDevice::processHeld): the production device behind the
// production transport, on a renderer that counts what it is asked, with the
// gate the runtime closes while the application is in the background and the
// guest keeps running (Andarium's Keep media playing).
//
// A command that needs nothing of the host's GPU is answered at once: the
// display and the memory report, a cursor command and a capability set the
// device has fetched. Nothing reaches the renderer while the gate is closed:
// every row counts what it was asked.
//
// Each row names the mutant that turns it red, which the row's author ran.
#include "held_gate_support.hpp"

#include <cstdio>
#include <cstdlib>
#include <functional>
#include <string>
#include <thread>

namespace uml::gpu::testing {
namespace {

using Events = std::vector<std::string>;

/* A request that needs nothing of the host's GPU, and that the device
 * answers while the gate is closed: the display, the memory report and a
 * cursor command. The cursor command is consumed.
 * Mutant: the device answers none of them while held. */
void queriesAreAnsweredFromTheDevicesOwnFigures()
{
    HeldSetup setup;
    setup.renderer = [](FenceHoldingRenderer& renderer) { renderer.offerDeviceMemory(true); };
    withClosedGate([](Held& held) {
        const auto info = send(held, displayInfoQuery(), sizeof(protocol::GpuDisplayInfo));
        const auto memory = send(held, memoryQuery(), sizeof(virtio_gpu_uml_memory));
        requireAnsweredWithoutTheGpu(held, 2, "a query was not answered while the gate was closed");
        require(held.guest.responseType(info) == GpuResponse::okDisplayInfo);
        require(held.guest.responseType(memory) == GpuResponse::okUmlMemory);
        held.guest.postCursor(cursorCommand());
        held.guest.kickCursor();
        awaitCondition([&] { return held.guest.cursorUsed() == 1; });
        require(held.calls() == 0, "a cursor command reached the renderer");
    }, setup);
}

/* A query for a capability set that the guest has fetched already is
 * answered from the device's copy, with nothing asked of the renderer, and so
 * is one of a kind the device does not offer, which it refuses; a set it has
 * not fetched stays in its ring, with the requests behind it, and runs when
 * the gate opens.
 * Mutant: the capability sets are not kept (the device asks the renderer
 * each time, so the cached query waits as the uncached one does). */
void aCachedCapsetIsAnsweredAndAnUncachedOneWaits()
{
    HeldSetup setup;
    setup.beforeHold = [](OpenGate& open) {
        constexpr std::size_t room = sizeof(protocol::GpuCapsetInfo);
        const auto fetched = sendOpen(open, capsetInfoQuery(protocol::virglCapsetIndex), room);
        require(open.guest.responseType(fetched) == GpuResponse::okCapsetInfo);
    };
    withClosedGate([](Held& held) {
        constexpr std::size_t room = sizeof(protocol::GpuCapsetInfo);
        const auto cached = send(held, capsetInfoQuery(protocol::virglCapsetIndex), room);
        const auto refused = send(held, capsetQuery(99));
        requireAnsweredWithoutTheGpu(held, 2,
            "a capability set that was fetched was not answered while the gate was closed");
        require(held.guest.responseType(cached) == GpuResponse::okCapsetInfo);
        require(held.guest.responseType(refused) == GpuResponse::errorInvalidParameter);
        const auto uncached = send(held, capsetInfoQuery(protocol::virgl2CapsetIndex), room);
        const auto behind = send(held, capsetInfoQuery(protocol::virglCapsetIndex), room);
        held.guest.kickControl();
        settle(held.socket);
        require(held.answered() == 2 && held.calls() == 0,
                "an unfetched capability set was answered, or the renderer asked, while the gate was closed");
        releaseAndRequireAnswersInOrder(held, {cached, refused, uncached, behind});
        require((held.events() == Events {"capset " + std::to_string(protocol::virgl2CapsetId)}),
                "the renderer was asked for something other than the unfetched set, once");
        require(held.guest.responseType(uncached) == GpuResponse::okCapsetInfo);
    }, setup);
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
        {"queries", queriesAreAnsweredFromTheDevicesOwnFigures},
        {"cached-capset", aCachedCapsetIsAnsweredAndAnUncachedOneWaits},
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
    std::puts("gpu held spool ok");
    return 0;
}
