// SPDX-License-Identifier: GPL-2.0-or-later
//
// The Bluetooth HAL's state machine (android/lineage-24/overlay/bluetooth/
// hal_core.hpp) against a host stream that closes, stalls, answers late or not
// at all: what it writes to the host, and what it asks its owner to do.
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

#include "hal_core.hpp"
#include "require.hpp"

using namespace andarium::bluetooth;
using uml::testing::require;
using Bytes = std::vector<uint8_t>;
using Kind = Action::Kind;

namespace {
// The host's end: it keeps what the HAL writes, and reads it as the host does (the reader of the guest's
// stream is the rules the host closes the stream by), so that whatever the HAL does, it never writes a frame the
// host would close the stream on.
struct FakeWriter final : HostWriter {
    std::vector<Bytes> frames;
    bool accept = true;
    FrameReader host_reader{Direction::from_guest};
    FakeWriter() { require(host_reader.feed(hello(), [](const Frame&) {}), "the hello"); }
    bool write(std::span<const uint8_t> frame) override {
        if (!accept) return false;
        std::size_t seen = 0;
        require(host_reader.feed(frame, [&](const Frame&) { ++seen; }) && seen == 1,
                "the host reads every frame the HAL writes, as exactly one frame");
        frames.emplace_back(frame.begin(), frame.end());
        return true;
    }
};

const Bytes open_frame{0x80, 0x01, 0x00};
const Bytes ready_packet{0x02, 0x00};
const Bytes closed_frame{0x80, 0x03, 0x00};

std::vector<Kind> kinds(const Actions& actions) {
    std::vector<Kind> all;
    for (const auto& action : actions) all.push_back(action.kind);
    return all;
}

struct Rig {
    FakeWriter writer;
    HalCore core{writer};
    Actions out;
    Millis now = 1000;

    void clear() { out.clear(); }
    void connect() {  // the host's stream comes up, and its hello is read
        core.stream_accepted(now);
        core.host_hello(out);
    }
    void ready() {
        const Frame frame{FrameType::control, ready_packet};
        core.host_frame(frame, out);
    }
    // A stack opened over a stream that is up, READY answered.
    void opened() {
        connect();
        require(core.initialize(now, out) == InitStatus::success, "initialize");
        ready();
        clear();
        writer.frames.clear();
    }
};

// -- the open handshake, in both orders
void check_handshake() {
    {  // the stack first, the stream later
        Rig rig;
        require(rig.core.initialize(rig.now, rig.out) == InitStatus::success, "initialize succeeds");
        require(rig.core.client() == HalCore::Client::opening && rig.core.stream() == HalCore::Stream::none,
                "opening, no stream");
        require(rig.out.empty() && rig.writer.frames.empty(), "nothing is written before there is a stream");
        require(rig.core.deadline() == rig.now + ready_timeout, "READY is awaited for 30 s");
        rig.core.stream_accepted(rig.now + 10);
        require(rig.core.stream() == HalCore::Stream::greeting, "greeting");
        require(rig.writer.frames.empty(), "OPEN waits for the host's hello");
        require(rig.core.deadline() == rig.now + 10 + hello_timeout, "the hello is awaited for 5 s");
        rig.core.host_hello(rig.out);
        require(rig.core.stream() == HalCore::Stream::up && rig.writer.frames == std::vector<Bytes>{open_frame},
                "the hello brings OPEN");
        require(rig.out.empty() && rig.core.client() == HalCore::Client::opening, "still opening");
        rig.ready();
        require(rig.core.client() == HalCore::Client::open, "READY opens the stack");
        require(kinds(rig.out) == std::vector<Kind>{Kind::init_complete} && rig.out[0].status == InitStatus::success,
                "initializationComplete(SUCCESS)");
        require(!rig.core.deadline(), "no deadline once open");
    }
    {  // the stream first: initialize writes OPEN at once
        Rig rig;
        rig.connect();
        require(rig.writer.frames.empty(), "a stream alone writes nothing");
        require(!rig.core.deadline(), "no deadline with an up stream and no stack");
        require(rig.core.initialize(rig.now, rig.out) == InitStatus::success, "initialize");
        require(rig.writer.frames == std::vector<Bytes>{open_frame}, "OPEN at once");
        rig.ready();
        require(kinds(rig.out) == std::vector<Kind>{Kind::init_complete}, "complete");
    }
    {  // a second initialize is refused, whether opening or open, and changes nothing
        Rig rig;
        rig.connect();
        rig.core.initialize(rig.now, rig.out);
        require(rig.core.initialize(rig.now, rig.out) == InitStatus::already_initialized, "refused while opening");
        require(rig.writer.frames.size() == 1, "no second OPEN");
        rig.ready();
        require(rig.core.initialize(rig.now, rig.out) == InitStatus::already_initialized, "refused while open");
        require(rig.writer.frames.size() == 1 && rig.core.client() == HalCore::Client::open, "state unchanged");
    }
    {  // hello is ignored outside the greeting
        Rig rig;
        rig.core.host_hello(rig.out);
        require(rig.core.stream() == HalCore::Stream::none, "no stream from a stray hello");
        rig.connect();
        rig.core.host_hello(rig.out);
        require(rig.core.stream() == HalCore::Stream::up && rig.out.empty(), "a second hello changes nothing");
    }
}

// -- the stack's packets
void check_stack_packets() {
    Rig rig;
    rig.connect();
    // before the stack is open, a command is dropped
    rig.core.command_from_stack(Bytes{0x03, 0x0c, 0x00}, rig.out);
    rig.core.acl_from_stack(Bytes{0x01, 0x20, 0x00, 0x00}, rig.out);
    require(rig.writer.frames.empty() && rig.core.counters().dropped_from_stack == 2, "dropped before open");
    rig.core.initialize(rig.now, rig.out);
    rig.core.command_from_stack(Bytes{0x03, 0x0c, 0x00}, rig.out);
    require(rig.writer.frames.size() == 1 && rig.core.counters().dropped_from_stack == 3, "dropped while opening");
    rig.ready();
    rig.writer.frames.clear();
    rig.clear();

    rig.core.command_from_stack(Bytes{0x03, 0x0c, 0x00}, rig.out);
    rig.core.acl_from_stack(Bytes{0x01, 0x20, 0x01, 0x00, 0xaa}, rig.out);
    require(rig.writer.frames == (std::vector<Bytes>{{0x01, 0x03, 0x0c, 0x00}, {0x02, 0x01, 0x20, 0x01, 0x00, 0xaa}}),
            "an open stack's packets are framed, in order");
    require(rig.out.empty(), "writing asks for nothing");
    // a packet whose own length field is wrong is dropped, not written
    rig.core.command_from_stack(Bytes{0x03, 0x0c, 0x05}, rig.out);
    rig.core.command_from_stack(Bytes{}, rig.out);
    rig.core.acl_from_stack(Bytes{0x01, 0x20, 0x09, 0x00}, rig.out);
    Bytes long_acl(4 + 252);
    long_acl[2] = 252;
    rig.core.acl_from_stack(long_acl, rig.out);
    require(rig.writer.frames.size() == 2 && rig.core.counters().dropped_from_stack == 3 + 4, "bad packets dropped");
    require(rig.core.client() == HalCore::Client::open && rig.core.stream() == HalCore::Stream::up,
            "a bad packet from the stack does not end the link");
}

// -- the host's packets
void check_host_packets() {
    Rig rig;
    rig.connect();
    const Bytes event{0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00};
    const Bytes acl{0x01, 0x20, 0x02, 0x00, 0x04, 0x05};
    const auto deliver = [&](FrameType type, const Bytes& packet) {
        rig.core.host_frame(Frame{type, packet}, rig.out);
    };
    deliver(FrameType::event, event);
    deliver(FrameType::acl, acl);
    require(rig.out.empty() && rig.core.counters().dropped_from_host == 2, "dropped while no stack is open");
    rig.core.initialize(rig.now, rig.out);
    deliver(FrameType::event, event);
    require(rig.out.empty() && rig.core.counters().dropped_from_host == 3, "dropped while the stack is opening");
    rig.ready();
    rig.clear();
    deliver(FrameType::event, event);
    deliver(FrameType::acl, acl);
    deliver(FrameType::event, event);
    require(kinds(rig.out) == std::vector<Kind>{Kind::event_to_stack, Kind::acl_to_stack, Kind::event_to_stack},
            "delivered in order");
    require(rig.out[0].packet == event && rig.out[1].packet == acl && rig.out[2].packet == event, "with their bytes");
    rig.clear();
    // a control frame of another kind is skipped, a command from the host is ignored, an extra READY counted
    rig.core.host_frame(Frame{FrameType::control, Bytes{0x7f, 0x01, 0x00}}, rig.out);
    rig.core.host_frame(Frame{FrameType::control, Bytes{0x03, 0x00}}, rig.out);
    rig.core.host_frame(Frame{FrameType::command, Bytes{0x03, 0x0c, 0x00}}, rig.out);
    require(rig.out.empty() && rig.core.client() == HalCore::Client::open, "skipped");
    require(rig.core.counters().unexpected_ready == 0, "none unexpected yet");
    rig.ready();
    require(rig.out.empty() && rig.core.counters().unexpected_ready == 1, "a READY nobody asked for is counted");
    require(rig.core.client() == HalCore::Client::open, "and changes nothing");
}

// -- the deadlines
void check_deadlines() {
    {  // READY never comes
        Rig rig;
        rig.connect();
        rig.core.initialize(rig.now, rig.out);
        rig.writer.frames.clear();
        rig.core.tick(rig.now + ready_timeout - 1, rig.out);
        require(rig.out.empty() && rig.core.client() == HalCore::Client::opening, "29.999 s waits");
        rig.core.tick(rig.now + ready_timeout, rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::init_complete} &&
                    rig.out[0].status == InitStatus::hardware_initialization_error,
                "30 s is a hardware initialization error");
        require(rig.writer.frames == std::vector<Bytes>{closed_frame}, "the host is told CLOSED");
        require(rig.core.client() == HalCore::Client::closed && !rig.core.deadline(), "closed, no deadline");
        require(rig.core.stream() == HalCore::Stream::up, "the stream stays");
        rig.clear();
        // a READY that comes late answers the OPEN: it is not unexpected, and opens nothing
        rig.ready();
        require(rig.out.empty() && rig.core.counters().unexpected_ready == 0 && rig.core.client() == HalCore::Client::closed,
                "a late READY is absorbed");
        // and the stack may try again
        rig.writer.frames.clear();
        require(rig.core.initialize(rig.now + 40000, rig.out) == InitStatus::success, "a new initialize");
        require(rig.writer.frames == std::vector<Bytes>{open_frame}, "a new OPEN");
    }
    {  // there is no host at all: the stack is told, no frame is written, the stream is not made up
        Rig rig;
        rig.core.initialize(rig.now, rig.out);
        rig.core.tick(rig.now + ready_timeout, rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::init_complete} &&
                    rig.out[0].status == InitStatus::hardware_initialization_error,
                "no host: error");
        require(rig.writer.frames.empty() && rig.core.client() == HalCore::Client::closed, "nothing written");
    }
    {  // the host's hello never comes: the stream is dropped, and the stack that waits for it is ended
        Rig rig;
        rig.core.initialize(rig.now, rig.out);
        rig.core.stream_accepted(rig.now);
        rig.core.tick(rig.now + hello_timeout - 1, rig.out);
        require(rig.out.empty(), "4.999 s waits");
        rig.core.tick(rig.now + hello_timeout, rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::drop_stream, Kind::exit_process}, "5 s ends the stream");
        require(rig.core.stream() == HalCore::Stream::none && rig.core.client() == HalCore::Client::closed,
                "no stream, no stack");
        require(!rig.core.deadline(), "no deadline");
    }
    {  // the same with no stack: the stream is dropped and the HAL goes on
        Rig rig;
        rig.core.stream_accepted(rig.now);
        rig.core.tick(rig.now + hello_timeout, rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::drop_stream}, "no exit with no stack");
        rig.core.stream_accepted(rig.now + 9000);  // the next host is welcome
        require(rig.core.stream() == HalCore::Stream::greeting, "listening again");
    }
    {  // the nearest deadline is reported; when both are past the hello's wins
        Rig rig;
        rig.core.initialize(rig.now, rig.out);
        rig.core.stream_accepted(rig.now + 100);
        require(rig.core.deadline() == rig.now + 100 + hello_timeout, "the hello comes first");
        rig.core.tick(rig.now + 100 + ready_timeout, rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::drop_stream, Kind::exit_process}, "the hello's deadline wins");
    }
}

// -- close and death of the stack
void check_close() {
    {
        Rig rig;
        rig.opened();
        rig.core.close(rig.out);
        require(rig.writer.frames == std::vector<Bytes>{closed_frame} && rig.out.empty(), "CLOSED to the host");
        require(rig.core.client() == HalCore::Client::closed && rig.core.stream() == HalCore::Stream::up,
                "closed; the stream stays for the next stack");
        rig.core.close(rig.out);
        require(rig.writer.frames.size() == 1, "a second close writes nothing");
        rig.core.command_from_stack(Bytes{0x03, 0x0c, 0x00}, rig.out);
        rig.core.host_frame(Frame{FrameType::event, Bytes{0x3e, 0x00}}, rig.out);
        require(rig.writer.frames.size() == 1 && rig.out.empty(), "nothing flows after close");
        // the next stack opens on the same stream
        require(rig.core.initialize(rig.now, rig.out) == InitStatus::success, "initialize again");
        require(rig.writer.frames.size() == 2 && rig.writer.frames[1] == open_frame, "a new OPEN");
        rig.ready();
        require(rig.core.client() == HalCore::Client::open, "open again");
    }
    {  // the stack dies: the host hears CLOSED and the HAL stays
        Rig rig;
        rig.opened();
        rig.core.client_died(rig.out);
        require(rig.writer.frames == std::vector<Bytes>{closed_frame} && rig.out.empty(), "death is a close");
        require(rig.core.client() == HalCore::Client::closed, "closed");
    }
    {  // close while opening and no OPEN sent: nothing to say
        Rig rig;
        rig.core.initialize(rig.now, rig.out);
        rig.core.close(rig.out);
        require(rig.writer.frames.empty() && !rig.core.deadline(), "nothing written, no deadline");
    }
    {  // close while opening, OPEN sent: CLOSED follows; both READYs the host owes are absorbed in order
        Rig rig;
        rig.connect();
        rig.core.initialize(rig.now, rig.out);
        rig.core.close(rig.out);
        require(rig.writer.frames == (std::vector<Bytes>{open_frame, closed_frame}), "OPEN then CLOSED");
        rig.core.initialize(rig.now, rig.out);
        require(rig.writer.frames.size() == 3 && rig.writer.frames[2] == open_frame, "a second OPEN");
        rig.ready();
        require(rig.core.client() == HalCore::Client::opening && rig.out.empty(),
                "the first READY answers the first OPEN");
        rig.ready();
        require(rig.core.client() == HalCore::Client::open && kinds(rig.out) == std::vector<Kind>{Kind::init_complete},
                "the second opens");
        rig.ready();
        require(rig.core.counters().unexpected_ready == 1, "a third is unexpected");
    }
}

// -- the stream ends, or a write does not go
void check_stream_loss() {
    {  // with a stack open the HAL exits
        Rig rig;
        rig.opened();
        rig.core.stream_lost(rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::drop_stream, Kind::exit_process}, "drop and exit");
        require(rig.core.stream() == HalCore::Stream::none && rig.core.client() == HalCore::Client::closed &&
                    !rig.core.deadline(),
                "no stream, no stack, no deadline");
        rig.clear();
        rig.core.stream_lost(rig.out);
        require(rig.out.empty(), "a second loss says nothing");
    }
    {  // with a stack opening, too
        Rig rig;
        rig.core.initialize(rig.now, rig.out);
        rig.core.stream_accepted(rig.now);
        rig.core.stream_lost(rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::drop_stream, Kind::exit_process}, "opening: exit");
    }
    {  // with no stack the HAL listens again
        Rig rig;
        rig.connect();
        rig.core.stream_lost(rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::drop_stream}, "drop only");
        rig.clear();
        rig.connect();
        require(rig.core.stream() == HalCore::Stream::up, "a new host");
        require(rig.core.initialize(rig.now, rig.out) == InitStatus::success && rig.writer.frames.back() == open_frame,
                "and a new stack");
    }
    {  // a reconnect forgets the last stream's unanswered OPEN
        Rig rig;
        rig.connect();
        rig.core.initialize(rig.now, rig.out);
        rig.core.close(rig.out);
        rig.core.stream_lost(rig.out);
        rig.clear();
        rig.connect();
        rig.ready();
        require(rig.core.counters().unexpected_ready == 1, "a READY on a new stream with no OPEN is unexpected");
    }
    {  // a write that fails is a lost link, whichever frame it was
        Rig rig;
        rig.opened();
        rig.writer.accept = false;
        rig.core.command_from_stack(Bytes{0x03, 0x0c, 0x00}, rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::drop_stream, Kind::exit_process}, "a command's write");
        rig.clear();
        rig.writer.accept = true;
        rig.core.command_from_stack(Bytes{0x03, 0x0c, 0x00}, rig.out);
        require(rig.out.empty() && rig.writer.frames.empty(), "a lost link writes nothing, the stack is gone");
    }
    {
        Rig rig;
        rig.opened();
        rig.writer.accept = false;
        rig.core.acl_from_stack(Bytes{0x01, 0x20, 0x00, 0x00}, rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::drop_stream, Kind::exit_process}, "an ACL write");
    }
    {  // OPEN not written
        Rig rig;
        rig.core.stream_accepted(rig.now);
        rig.core.host_hello(rig.out);
        rig.writer.accept = false;
        rig.core.initialize(rig.now, rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::drop_stream, Kind::exit_process}, "OPEN's write");
        require(rig.core.client() == HalCore::Client::closed, "the stack is gone");
    }
    {  // CLOSED not written: the stack has left already, so the HAL only drops the stream
        Rig rig;
        rig.opened();
        rig.writer.accept = false;
        rig.core.close(rig.out);
        require(kinds(rig.out) == std::vector<Kind>{Kind::drop_stream}, "CLOSED's write");
        require(rig.core.client() == HalCore::Client::closed && rig.core.stream() == HalCore::Stream::none, "gone");
    }
}
// -- random walks: every call, in any order, with failing writes
// The invariants hold after each step whatever came before: an open stack is on an up stream, the HAL exits only
// with a stack that was open or opening, one initialize is completed at most once and only by a READY, a closed
// stack has no deadline of its own, and every frame written is one the host reads (FakeWriter).
void check_random_walks() {
    for (uint64_t seed = 1; seed <= 60; ++seed) {
        Rig rig;
        uint64_t state = seed * 0x9e3779b97f4a7c15ULL;
        const auto next = [&] {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            return state;
        };
        const Bytes command{0x03, 0x0c, 0x00};
        const Bytes acl_packet{0x01, 0x20, 0x01, 0x00, 0xaa};
        const Bytes event{0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00};
        uint32_t completed = 0;  // completions since the stack last opened
        for (int step = 0; step < 3000; ++step) {
            rig.out.clear();
            const auto client_before = rig.core.client();
            bool initialized = false;  // the step opened a stack
            switch (next() % 15) {
                case 0:
                    if (rig.core.initialize(rig.now, rig.out) == InitStatus::success) completed = 0, initialized = true;
                    break;
                case 1: rig.core.close(rig.out); break;
                case 2: rig.core.client_died(rig.out); break;
                case 3: rig.core.command_from_stack(command, rig.out); break;
                case 4: rig.core.acl_from_stack(acl_packet, rig.out); break;
                case 5:
                    // the owner accepts a host only when no stream is live
                    if (rig.core.stream() == HalCore::Stream::none) {
                        rig.core.stream_accepted(rig.now);
                        rig.writer.accept = (next() % 8) != 0;
                    }
                    break;
                case 6: rig.core.host_hello(rig.out); break;
                case 7: rig.ready(); break;
                case 8: rig.core.host_frame(Frame{FrameType::event, event}, rig.out); break;
                case 9: rig.core.host_frame(Frame{FrameType::acl, acl_packet}, rig.out); break;
                case 10: rig.core.stream_lost(rig.out); break;
                case 11: rig.now += Millis(next() % 12000); rig.core.tick(rig.now, rig.out); break;
                case 12: rig.writer.accept = !rig.writer.accept; break;
                case 13: rig.core.host_frame(Frame{FrameType::control, Bytes{0x7f, 0x00}}, rig.out); break;
                case 14: rig.now += Millis(next() % 40000); rig.core.tick(rig.now, rig.out); break;
            }
            std::size_t exits = 0, completes = 0;
            for (const auto& action : rig.out) {
                exits += action.kind == Kind::exit_process;
                if (action.kind == Kind::init_complete) {
                    ++completes;
                    if (action.status == InitStatus::success) {
                        require(client_before == HalCore::Client::opening && rig.core.client() == HalCore::Client::open,
                                "success completes an opening stack, and opens it");
                    } else {
                        require(client_before == HalCore::Client::opening && rig.core.client() == HalCore::Client::closed,
                                "an error completes an opening stack, and leaves none");
                    }
                }
            }
            require(exits <= 1 && completes <= 1, "one exit and one completion at most per step");
            if (exits) {
                require((client_before != HalCore::Client::closed || initialized) &&
                            rig.core.client() == HalCore::Client::closed,
                        "the HAL exits only for a stack that was there, and leaves none");
            }
            completed += uint32_t(completes);
            require(completed <= 1, "an initialize is completed once");
            if (rig.core.client() == HalCore::Client::open) {
                require(rig.core.stream() == HalCore::Stream::up, "an open stack is on an up stream");
                require(!rig.core.deadline(), "an open stack waits for nothing");
            }
            if (rig.core.client() == HalCore::Client::opening) require(rig.core.deadline().has_value(), "an opening stack has its deadline");
            if (rig.core.stream() == HalCore::Stream::greeting) require(rig.core.deadline().has_value(), "a greeting stream has its deadline");
            if (rig.core.stream() == HalCore::Stream::none && rig.core.client() == HalCore::Client::closed) {
                require(!rig.core.deadline(), "nothing to wait for");
            }
        }
    }
}
}  // namespace

int main() {
    check_handshake();
    check_stack_packets();
    check_host_packets();
    check_deadlines();
    check_close();
    check_stream_loss();
    check_random_walks();
    std::puts("bluetooth core: ok");
    return 0;
}
