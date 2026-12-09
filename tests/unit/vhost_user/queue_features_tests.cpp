// SPDX-License-Identifier: GPL-2.0-or-later
// The two split-queue features the transport implements for every device it
// serves, behind the real transport.
//
// GET_FEATURES offers VIRTIO_F_EVENT_IDX and VIRTIO_F_INDIRECT_DESC while the
// transport's protocol bits name neither and the protocol-feature reply stays a
// separate table. With EVENT_IDX negotiated the notification is decided by
// `used_event`, one u16 past the available ring's u16 entries, through
// vring_need_event's half-range comparison. A queue running with the guest's
// kicks suppressed records the index it took in `avail_event`, one u16 past the
// used ring's 8 byte elements, and the published index when it releases them. A
// buffer behind an indirect descriptor table reaches the same buffers as the
// direct chain that names it.
#include "gpu_test_support.hpp"

#include <array>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <memory>
#include <thread>
#include <vector>

namespace {

using namespace uml::gpu::testing;
using uml::gpu::VhostUserServer;
using uml::testing::require;
using uml::testing::waitUntil;
using uml::virtio::VhostUserDevice;
using uml::virtio::VhostUserQueueAction;
using uml::virtio::VhostUserQueueResult;
namespace protocol = uml::gpu::protocol;

/* A device of one queue that answers a request with its first tag twice. While
 * `blocked` is set it stays in the request it took, which is how a test keeps a
 * queue running with the guest's kicks suppressed. */
class EchoDevice final : public VhostUserDevice {
public:
    [[nodiscard]] const char* name() const noexcept override { return "echo"; }
    [[nodiscard]] std::uint64_t features() const noexcept override { return 0; }
    [[nodiscard]] std::size_t queueCount() const noexcept override { return 1; }
    [[nodiscard]] std::vector<std::uint8_t> configuration() const override
    {
        return {0, 0, 0, 0};
    }
    void writeConfiguration(
        std::uint32_t, std::uint32_t, std::span<const std::uint8_t>) override
    {
    }
    /* The kick is answered before the queue runs, which is the path that
     * suppresses the guest's kicks while the queue runs. */
    [[nodiscard]] bool answersKicksBeforeRunning() const noexcept override
    {
        return true;
    }
    [[nodiscard]] VhostUserQueueResult processQueue(
        std::uint32_t,
        std::uint64_t,
        std::span<const std::uint8_t> request,
        std::size_t) override
    {
        entered.store(true, std::memory_order_release);
        while (blocked.load(std::memory_order_acquire))
            std::this_thread::sleep_for(std::chrono::milliseconds {1});
        requests.fetch_add(1, std::memory_order_relaxed);
        if (request.empty())
            return {VhostUserQueueAction::retry, {}};
        return {
            VhostUserQueueAction::complete,
            uml::virtio::toBytes(request[0], request[0])};
    }
    void reset() noexcept override {}

    [[nodiscard]] unsigned requestCount() const
    {
        return requests.load(std::memory_order_relaxed);
    }

    std::atomic_bool entered {};
    std::atomic_bool blocked {};
    std::atomic<unsigned> requests {};
};

/* The two event index tails of the queue in `ring`, at the offsets the guest
 * driver and the device each use. */
class EventTails {
public:
    EventTails(const SplitRing& ring, std::uint16_t queueSize)
        : ring_(ring), queueSize_(queueSize)
    {
    }

    [[nodiscard]] std::uint16_t usedEvent() const { return word(usedEventAt()); }
    void setUsedEvent(std::uint16_t value) const { store(usedEventAt(), value); }
    [[nodiscard]] std::uint16_t availEvent() const
    {
        return word(availEventAt());
    }
    void setAvailEvent(std::uint16_t value) const
    {
        store(availEventAt(), value);
    }
    [[nodiscard]] std::size_t usedEventAt() const
    {
        return SplitRing::availableOffset +
            protocol::usedEventOffset(queueSize_);
    }
    [[nodiscard]] std::size_t availEventAt() const
    {
        return SplitRing::usedOffset + protocol::availEventOffset(queueSize_);
    }

private:
    /* The server writes both tails from its own thread, so the test reads and
     * writes them as the ring's own index words are. */
    [[nodiscard]] std::uint16_t word(std::size_t offset) const
    {
        return std::atomic_ref<std::uint16_t>(
                   *reinterpret_cast<std::uint16_t*>(
                       ring_.memory().data() + offset))
            .load(std::memory_order_acquire);
    }
    void store(std::size_t offset, std::uint16_t value) const
    {
        std::atomic_ref<std::uint16_t>(
            *reinterpret_cast<std::uint16_t*>(
                ring_.memory().data() + offset))
            .store(value, std::memory_order_release);
    }

    const SplitRing& ring_;
    std::uint16_t queueSize_;
};

/* Negotiates the features GET_FEATURES offers, as a front end that read them
 * does. */
void negotiateOfferedFeatures(int socket)
{
    const auto offered = getFeatures(socket);
    sendRequest(
        socket, protocol::VhostRequest::setFeatures, bytesOf(offered), {},
        false);
}

/* Writes a chain of descriptors at ring indices `first` onward. The guest
 * publishes the head last, so this alone makes nothing available. */
void writeChain(
    SplitRing& ring,
    std::uint16_t first,
    std::span<const protocol::VirtqueueDescriptor> chain)
{
    std::memcpy(
        ring.memory().data() + SplitRing::descriptorOffset +
            first * sizeof(protocol::VirtqueueDescriptor),
        chain.data(),
        chain.size_bytes());
}

/* Writes one available-ring entry at `slot`. */
void writeAvailableEntry(
    SplitRing& ring, std::uint16_t slot, std::uint16_t head)
{
    std::memcpy(
        ring.memory().data() + SplitRing::availableOffset +
            protocol::splitRingHeaderSize + slot * sizeof(std::uint16_t),
        &head,
        sizeof(head));
}

/* Writes the request byte at `requestOffset` and queues a two-descriptor chain
 * for it at ring index `first`, with the response at `responseOffset`. */
void queueRequest(
    SplitRing& ring,
    std::uint16_t first,
    std::uint16_t slot,
    std::size_t requestOffset,
    std::uint8_t tag,
    std::size_t responseOffset)
{
    ring.memory()[requestOffset] = tag;
    const auto chain = requestChain(requestOffset, 1, responseOffset, 8, first);
    writeChain(ring, first, chain);
    writeAvailableEntry(ring, slot, first);
}

/* Whether the guest's call descriptor became readable within `milliseconds`,
 * which it drains when it does. */
bool callArrived(const Pipe& call, int milliseconds)
{
    pollfd ready {.fd = call.readEnd.get(), .events = POLLIN, .revents = 0};
    if (::poll(&ready, 1, milliseconds) != 1)
        return false;
    std::uint64_t count {};
    readExact(call.readEnd.get(), &count, sizeof(count));
    return true;
}

/* GET_FEATURES offers the two queue features beside the transport's own bits,
 * and the protocol-feature reply keeps its separate table. */
void theTwoQueueFeaturesAreOfferedApartFromTheProtocolTable()
{
    auto device = std::make_unique<EchoDevice>();
    VhostUserServer server {std::move(device)};
    withServerConnection(server, [](int socket) {
        const auto features = getFeatures(socket);
        require(
            (features & protocol::virtioFeatureEventIdx) != 0,
            "GET_FEATURES did not offer VIRTIO_F_EVENT_IDX");
        require(
            (features & protocol::virtioFeatureIndirectDesc) != 0,
            "GET_FEATURES did not offer VIRTIO_F_INDIRECT_DESC");
        require(
            (features & protocol::vhostFeatureProtocol) != 0,
            "GET_FEATURES dropped the vhost-user protocol bit");
        require(
            (features & protocol::virtioFeatureVersion1) != 0,
            "GET_FEATURES dropped VIRTIO_F_VERSION_1");
        require(
            VhostUserDevice::queueFeatures() ==
                (protocol::virtioFeatureEventIdx |
                 protocol::virtioFeatureIndirectDesc),
            "the transport's queue features are not the two it implements");

        sendRequest(
            socket, protocol::VhostRequest::getProtocolFeatures, {}, {}, false);
        const auto protocolFeatures = readValueReply<std::uint64_t>(
            socket, protocol::VhostRequest::getProtocolFeatures);
        require(
            (protocolFeatures & protocol::protocolFeatureReplyAck) != 0,
            "the protocol table lost its usual bits");
        require(
            (protocolFeatures & protocol::virtioFeatureEventIdx) == 0 &&
                (protocolFeatures & protocol::virtioFeatureIndirectDesc) == 0,
            "a virtio device feature reached the protocol table");
    });
}

/* The two tails use the stride their own ring array has. A queue of 256 entries
 * puts them 1536 bytes apart, so an edit that gives them one stride fails. */
void theTwoTailsUseTheStridesTheirRingsHave()
{
    constexpr std::uint16_t ringSize = protocol::maximumVirtqueueSize;
    constexpr std::size_t headerBytes = 4;
    require(
        protocol::usedEventOffset(ringSize) ==
            headerBytes + 2U * static_cast<std::size_t>(ringSize),
        "used_event is not past the available ring's u16 entries");
    require(
        protocol::availEventOffset(ringSize) ==
            headerBytes +
                sizeof(protocol::VirtqueueUsedElement) *
                    static_cast<std::size_t>(ringSize),
        "avail_event is not past the used ring's 8 byte elements");
    require(
        protocol::usedEventOffset(8) == headerBytes + 16 &&
            protocol::availEventOffset(8) == headerBytes + 64,
        "the tails of a small queue are misplaced");
}

/* With EVENT_IDX negotiated, a queue whose used index has not passed
 * `used_event` sends no call; the entry that passes it does. */
void anEventIndexedQueueSignalsOnlyPastItsUsedEvent()
{
    auto device = std::make_unique<EchoDevice>();
    auto* echo = device.get();
    VhostUserServer server {std::move(device)};
    SplitRing ring;
    withServerConnection(server, [&](int socket) {
        negotiateOfferedFeatures(socket);
        configureMemory(socket, ring.descriptor());
        auto channels = startQueue(socket, ring, 0);
        EventTails tails {ring, 8};

        /* The driver asks to hear of used index 1, so the first completion,
         * which publishes that index, must not call it. */
        tails.setUsedEvent(1);
        queueRequest(ring, 0, 0, 0x700, 0x41, 0x740);
        ring.setAvailableIndex(1);
        writeKick(channels.kick);
        awaitCondition([&] { return ring.usedIndex() == 1; });
        require(echo->requestCount() == 1, "the first request did not run");
        require(
            !callArrived(channels.call, 200),
            "a queue signalled without passing its used_event");

        /* The second completion publishes used index 2, which passes it. */
        queueRequest(ring, 2, 1, 0x780, 0x42, 0x7c0);
        ring.setAvailableIndex(2);
        writeKick(channels.kick);
        awaitCondition([&] { return ring.usedIndex() == 2; });
        require(
            callArrived(channels.call, 2000),
            "the completion that passed used_event sent no call");
        require(ring.usedElement(0).id == 0, "the first completion was not used");
        require(ring.usedElement(1).id == 2, "the passing completion was not used");
        require(
            ring.memory()[0x740] == 0x41 && ring.memory()[0x7c0] == 0x42,
            "a response reached the wrong buffer");
    });
}

/* A queue running with the guest's kicks suppressed records the index it took
 * in `avail_event`, and the published index when it releases them. */
void aSuppressedQueueRecordsAvailEvent()
{
    auto device = std::make_unique<EchoDevice>();
    auto* echo = device.get();
    VhostUserServer server {std::move(device)};
    SplitRing ring;
    withServerConnection(server, [&](int socket) {
        negotiateOfferedFeatures(socket);
        constexpr std::uint64_t protocolFeatures =
            protocol::protocolFeatureReplyAck |
            protocol::protocolFeatureInbandNotifications |
            protocol::protocolFeatureSlaveRequest;
        sendRequestAndReadAcknowledgement(
            socket,
            protocol::VhostRequest::setProtocolFeatures,
            bytesOf(protocolFeatures));
        configureMemory(socket, ring.descriptor());
        const auto channels = startQueue(socket, ring, 0);
        EventTails tails {ring, 8};
        tails.setAvailEvent(5);

        echo->blocked.store(true, std::memory_order_release);
        queueRequest(ring, 0, 0, 0x700, 0x51, 0x740);
        ring.setAvailableIndex(1);
        /* An in-band kick that asks for its answer: the server answers it and
         * then runs the queue with the guest's kicks off. */
        const protocol::VringState kick {.index = 0, .value = 0};
        sendRequest(
            socket, protocol::VhostRequest::vringKick, bytesOf(kick));
        const auto answered = [&] {
            readAcknowledgement(socket, protocol::VhostRequest::vringKick);
        };
        answered();
        require(
            waitUntil(
                [&] { return echo->entered.load(std::memory_order_acquire); },
                std::chrono::seconds {2}),
            "the queue did not run");
        /* Suppressed, the server names the last available index it took. */
        require(
            waitUntil(
                [&] { return tails.availEvent() == 0; },
                std::chrono::seconds {2}),
            "the suppressed queue did not record the index it took");

        echo->blocked.store(false, std::memory_order_release);
        awaitCondition([&] { return ring.usedIndex() == 1; });
        /* Released, it names the index now published. */
        require(
            waitUntil(
                [&] { return tails.availEvent() == 1; },
                std::chrono::seconds {2}),
            "the releasing write did not name the published index");
        require(
            tails.usedEvent() == 0,
            "the device wrote the driver's used_event tail");
    });
}

/* A buffer behind an indirect descriptor table reaches the same buffers, and
 * completes with its own used entry, as the direct chain beside it. The
 * descriptor that refers to the table carries F_WRITE, which
 * VIRTIO_F_INDIRECT_DESC 2.7.5.3.2 makes the device ignore: the referring
 * descriptor names no buffer of its own. */
void anIndirectTableReachesTheSameBuffers()
{
    auto device = std::make_unique<EchoDevice>();
    auto* echo = device.get();
    VhostUserServer server {std::move(device)};
    SplitRing ring;
    withServerConnection(server, [&](int socket) {
        negotiateOfferedFeatures(socket);
        configureMemory(socket, ring.descriptor());
        const auto channels = startQueue(socket, ring, 0);

        constexpr std::size_t tableOffset = 0x380;
        constexpr std::size_t indirectRequest = 0x700;
        constexpr std::size_t indirectResponse = 0x740;
        constexpr std::size_t directRequest = 0x780;
        constexpr std::size_t directResponse = 0x7c0;

        const std::array<protocol::VirtqueueDescriptor, 2> table {{
            {.address = SplitRing::guestBase + indirectRequest,
             .length = 1,
             .flags = protocol::descriptorNext,
             .next = 1},
            {.address = SplitRing::guestBase + indirectResponse,
             .length = 8,
             .flags = protocol::descriptorWrite,
             .next = 0},
        }};
        constexpr std::size_t tableBytes =
            table.size() * sizeof(protocol::VirtqueueDescriptor);
        std::memcpy(
            ring.memory().data() + tableOffset, table.data(), tableBytes);
        ring.memory()[indirectRequest] = 0x61;
        const std::array<protocol::VirtqueueDescriptor, 1> indirect {{
            {.address = SplitRing::guestBase + tableOffset,
             .length = static_cast<std::uint32_t>(tableBytes),
             .flags = protocol::descriptorIndirect |
                      protocol::descriptorWrite,
             .next = 0},
        }};
        writeChain(ring, 0, indirect);
        writeAvailableEntry(ring, 0, 0);
        queueRequest(ring, 2, 1, directRequest, 0x61, directResponse);
        ring.setAvailableIndex(2);

        writeKick(channels.kick);
        awaitCondition([&] { return ring.usedIndex() == 2; });
        require(echo->requestCount() == 2, "both chains reached the device");
        require(
            ring.usedElement(0).id == 0 && ring.usedElement(0).length == 2,
            "the indirect chain did not complete with its own used entry");
        require(
            ring.usedElement(1).id == 2 && ring.usedElement(1).length == 2,
            "the direct chain did not complete");
        require(
            ring.memory()[indirectResponse] == 0x61 &&
                ring.memory()[indirectResponse + 1] == 0x61,
            "the indirect chain's response reached the wrong buffer");
        require(
            ring.memory()[directResponse] == 0x61 &&
                ring.memory()[directResponse + 1] == 0x61,
            "the direct chain's response reached the wrong buffer");
    });
}

} // namespace

int main()
{
    theTwoQueueFeaturesAreOfferedApartFromTheProtocolTable();
    theTwoTailsUseTheStridesTheirRingsHave();
    anEventIndexedQueueSignalsOnlyPastItsUsedEvent();
    aSuppressedQueueRecordsAvailEvent();
    anIndirectTableReachesTheSameBuffers();
    std::puts("queue feature tests passed");
    return 0;
}
