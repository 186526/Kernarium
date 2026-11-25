// SPDX-License-Identifier: GPL-2.0-or-later
package com.kernarium.media;

import java.io.IOException;
import java.util.Arrays;
import java.util.Map;

/** The bridge's machine, driven by a script: pacing, change detection, artwork, commands and failures. */
public final class BridgeTest {
    private BridgeTest() {}

    private static final int HELLO = Protocol.HELLO;
    private static final int NOW = Protocol.NOW;
    private static final int ARTWORK = Protocol.ARTWORK;
    private static final int RESULT = Protocol.RESULT;

    private static Bridge bridge(Fakes.Platform platform, Fakes.Sink sink) {
        return new Bridge(platform, sink, 1);
    }

    private static Command command(long id, int op, long argument, String packageName) {
        return new Command(id, op, argument, packageName);
    }

    public static void main(String[] args) throws Exception {
        start();
        pacing();
        changes();
        rereads();
        absence();
        artwork();
        artworkBudget();
        artworkFailures();
        commands();
        commandRate();
        failures();
        Check.pass("BridgeTest");
    }

    /** HELLO, then the first NOW at once, with the whole state; then nothing until something changes. */
    private static void start() throws Exception {
        Fakes.Platform platform = new Fakes.Platform();
        Fakes.Sink sink = new Fakes.Sink();
        Bridge bridge = bridge(platform, sink);
        platform.current = Fakes.snapshot(3, 1000, "One");
        long next = bridge.step(0);
        Check.equal(Arrays.asList(HELLO, NOW), sink.types(), "HELLO, then NOW");
        Map<String, String> hello = sink.decoded(0);
        Check.equal("1", hello.get("version"), "HELLO names the version");
        Map<String, String> now = sink.decoded(1);
        Check.equal("0", now.get("serial"), "the first serial is 0");
        Check.equal("1", now.get("present"), "present");
        Check.equal(Fakes.PACKAGE, now.get("package"), "package");
        Check.equal("3", now.get("state"), "state");
        Check.equal("1000", now.get("position"), "position as read");
        Check.equal("200000", now.get("duration"), "duration");
        Check.equal("0", now.get("artwork"), "no artwork");
        Check.equal(0L, next - 10_000, "a playing session is read again in 10 s");
        Check.equal(1, platform.reads, "one read");
        Check.equal(10_000L, bridge.step(1), "nothing but the reread is due");
        Check.equal(1, sink.frames.size() - 1, "nothing more was written");

        // A session that is not playing needs no timer: a silent guest is not woken for this.
        Fakes.Platform quiet = new Fakes.Platform();
        Fakes.Sink quietSink = new Fakes.Sink();
        Bridge quietBridge = bridge(quiet, quietSink);
        quiet.current = Fakes.snapshot(2, 1000, "One");
        Check.equal(Bridge.NEVER, quietBridge.step(0), "a paused session sets no timer");
        // No session at the start: HELLO, then NOW with present 0.
        Fakes.Platform empty = new Fakes.Platform();
        Fakes.Sink emptySink = new Fakes.Sink();
        Check.equal(Bridge.NEVER, bridge(empty, emptySink).step(0), "no session sets no timer");
        Check.equal("0", emptySink.decoded(1).get("present"), "NOW says that no session qualifies");
        Check.equal(2, emptySink.frames.size(), "and nothing else");
    }

    /** At most one read and one NOW every 250 ms, whatever the number of pokes. */
    private static void pacing() throws Exception {
        Fakes.Platform platform = new Fakes.Platform();
        Fakes.Sink sink = new Fakes.Sink();
        Bridge bridge = bridge(platform, sink);
        platform.current = Fakes.snapshot(2, 0, "T0");
        bridge.step(0);
        sink.clear();
        // A burst of changes: the platform changes the title every 5 ms for 3 seconds, and calls back every time.
        long wake = Bridge.NEVER;
        long lastSend = -1000;
        int sends = 0;
        for (long t = 5; t <= 3000; t += 5) {
            platform.current = Fakes.snapshot(2, 0, "T" + t);
            bridge.poke();
            int before = sink.frames.size();
            wake = bridge.step(t);
            while (wake <= t) {
                wake = bridge.step(t);
            }
            if (sink.frames.size() > before) {
                sends++;
                Check.isTrue(t - lastSend >= 250, "two NOW are at least 250 ms apart: " + lastSend + " and " + t);
                lastSend = t;
            }
        }
        Check.isTrue(sends >= 11 && sends <= 12, "about four a second over 3 seconds: " + sends);
        Check.isTrue(platform.reads <= 14, "and about four reads a second: " + platform.reads);
        // The change that came too soon is not lost: it goes out when the interval is over.
        Fakes.Platform trailing = new Fakes.Platform();
        Fakes.Sink trailingSink = new Fakes.Sink();
        Bridge trailingBridge = bridge(trailing, trailingSink);
        trailing.current = Fakes.snapshot(2, 0, "a");
        trailingBridge.step(0);
        trailingSink.clear();
        trailing.current = Fakes.snapshot(2, 0, "b");
        trailingBridge.poke();
        Check.equal(250L, trailingBridge.step(100), "a poke after 100 ms waits until 250");
        Check.equal(0, trailingSink.frames.size(), "and writes nothing yet");
        trailing.current = Fakes.snapshot(2, 0, "c");
        Check.equal(250L, trailingBridge.step(200), "still 250");
        trailingBridge.step(250);
        Check.equal(1, trailingSink.frames.size(), "at 250 one NOW goes out");
        Check.equal("63", trailingSink.decoded(0).get("title"), "with the latest title (c)");
        Check.equal("1", trailingSink.decoded(0).get("serial"), "and the next serial");
    }

    /** A NOW only when the host learns something; the position only when it jumped. */
    private static void changes() throws Exception {
        Fakes.Platform platform = new Fakes.Platform();
        Fakes.Sink sink = new Fakes.Sink();
        Bridge bridge = bridge(platform, sink);
        platform.current = Fakes.snapshot(3, 10_000, "Song");
        bridge.step(0);
        sink.clear();
        // The playback goes on as it said: no NOW at 5 s, 10 s, 15 s (a reread each time).
        long time = 0;
        for (int i = 1; i <= 3; i++) {
            time = i * 5000;
            platform.current = Fakes.snapshot(3, 10_000 + time, "Song");
            bridge.poke();
            bridge.step(time);
        }
        Check.equal(0, sink.frames.size(), "a position that is where it was said to be is no change");
        platform.current = Fakes.snapshot(3, 10_000 + time + 1900, "Song");
        bridge.poke();
        bridge.step(time + 300);
        Check.equal(0, sink.frames.size(), "a drift under 2 s is no change");
        platform.current = Fakes.snapshot(3, 60_000, "Song");
        bridge.poke();
        bridge.step(time + 700);
        Check.equal(1, sink.frames.size(), "a seek is a change");
        Check.equal("60000", sink.decoded(0).get("position"), "with the position it went to");
        sink.clear();
        // Paused: the position does not move, so any move is a seek.
        platform.current = Fakes.snapshot(2, 60_000, "Song");
        bridge.poke();
        bridge.step(time + 1000);
        Check.equal(1, sink.frames.size(), "the state is a change");
        platform.current = Fakes.snapshot(2, 60_000, "Song");
        bridge.poke();
        bridge.step(time + 10_000);
        platform.current = Fakes.snapshot(2, 63_000, "Song");
        bridge.poke();
        bridge.step(time + 11_000);
        Check.equal(2, sink.frames.size(), "a paused position that moved by 3 s is a seek");
        sink.clear();
        // Position known and unknown are a change; unknown to unknown is not.
        platform.current = Fakes.snapshot(2, -1, "Song");
        bridge.poke();
        bridge.step(time + 12_000);
        Check.equal(1, sink.frames.size(), "a position that became unknown");
        platform.current = Fakes.snapshot(2, -1, "Song");
        bridge.poke();
        bridge.step(time + 13_000);
        Check.equal(1, sink.frames.size(), "unknown twice is no change");
        // Every other field is a change.
        Snapshot base = Fakes.snapshot(2, -1, "Song");
        Snapshot[] others = {
            Fakes.snapshot(2, -1, "Other"),
            new Snapshot("org.example.other", 2, -1, 0f, Fakes.ALL_ACTIONS, 1, 2, 1, "Song", "Artist", "Album", 200000, null, "h"),
            new Snapshot(Fakes.PACKAGE, 2, -1, 0f, Fakes.ALL_ACTIONS, 1, 2, 1, "Song", "Another", "Album", 200000, null, "h"),
            new Snapshot(Fakes.PACKAGE, 2, -1, 0f, Fakes.ALL_ACTIONS, 1, 2, 1, "Song", "Artist", "Elsewhere", 200000, null, "h"),
            new Snapshot(Fakes.PACKAGE, 2, -1, 0f, Fakes.ALL_ACTIONS, 1, 2, 1, "Song", "Artist", "Album", 200001, null, "h"),
            new Snapshot(Fakes.PACKAGE, 2, -1, 0f, Fakes.ALL_ACTIONS & ~8L, 1, 2, 1, "Song", "Artist", "Album", 200000, null, "h"),
            new Snapshot(Fakes.PACKAGE, 2, -1, 0f, Fakes.ALL_ACTIONS, 0, 2, 1, "Song", "Artist", "Album", 200000, null, "h"),
            new Snapshot(Fakes.PACKAGE, 2, -1, 0f, Fakes.ALL_ACTIONS, 1, 3, 1, "Song", "Artist", "Album", 200000, null, "h"),
            new Snapshot(Fakes.PACKAGE, 2, -1, 0f, Fakes.ALL_ACTIONS, 1, 2, 2, "Song", "Artist", "Album", 200000, null, "h"),
            new Snapshot(Fakes.PACKAGE, 2, -1, 0.5f, Fakes.ALL_ACTIONS, 1, 2, 1, "Song", "Artist", "Album", 200000, null, "h"),
            new Snapshot(Fakes.PACKAGE, 6, -1, 0f, Fakes.ALL_ACTIONS, 1, 2, 1, "Song", "Artist", "Album", 200000, null, "h"),
        };
        Fakes.Platform each = new Fakes.Platform();
        long when = 0;
        for (int i = 0; i < others.length; i++) {
            Fakes.Sink eachSink = new Fakes.Sink();
            Bridge eachBridge = bridge(each, eachSink);
            each.current = base;
            eachBridge.step(when);
            eachSink.clear();
            each.current = others[i];
            eachBridge.poke();
            eachBridge.step(when + 250);
            Check.equal(1, eachSink.frames.size(), "a change of field " + i + " is sent");
            when += 1000;
        }
    }

    /** While the session plays it is read again every 10 s, though nothing called back. */
    private static void rereads() throws Exception {
        Fakes.Platform platform = new Fakes.Platform();
        Fakes.Sink sink = new Fakes.Sink();
        Bridge bridge = bridge(platform, sink);
        platform.current = Fakes.snapshot(3, 0, "Song");
        long wake = bridge.step(1000);
        Check.equal(11_000L, wake, "10 s after the read");
        Check.equal(1, platform.reads, "one read so far");
        wake = bridge.step(5000);
        Check.equal(11_000L, wake, "an early step changes nothing");
        Check.equal(1, platform.reads, "and reads nothing");
        platform.current = Fakes.snapshot(2, 10_000, "Song");
        wake = bridge.step(11_000);
        Check.equal(2, platform.reads, "the timer reads");
        Check.equal(3, sink.frames.size(), "and the pause it found is sent (HELLO, NOW, NOW)");
        Check.equal(Bridge.NEVER, wake, "a pause ends the timer");
    }

    /** A session that goes is one NOW with present 0, and no more until another comes. */
    private static void absence() throws Exception {
        Fakes.Platform platform = new Fakes.Platform();
        Fakes.Sink sink = new Fakes.Sink();
        Bridge bridge = bridge(platform, sink);
        platform.current = Fakes.snapshot(3, 0, "Song");
        bridge.step(0);
        sink.clear();
        platform.current = null;
        bridge.poke();
        bridge.step(300);
        Check.equal(1, sink.frames.size(), "the end of the session is sent");
        Check.equal("0", sink.decoded(0).get("present"), "as no session");
        Check.equal("1", sink.decoded(0).get("serial"), "with the next serial");
        bridge.poke();
        bridge.step(600);
        Check.equal(1, sink.frames.size(), "once");
        platform.current = Fakes.snapshot(3, 0, "Song");
        bridge.poke();
        bridge.step(900);
        Check.equal(2, sink.frames.size(), "a new session is sent again, even if it is the same");
        Check.equal("1", sink.decoded(1).get("present"), "present");
    }

    private static Fakes.Platform artworkPlatform(Object... keys) {
        Fakes.Platform platform = new Fakes.Platform();
        for (int i = 0; i < keys.length; i++) {
            platform.pictures.put(keys[i], Fakes.solid(8, 8, 0xFF000000 | (i + 1) * 0x101010));
        }
        return platform;
    }

    /** An ARTWORK comes right before the NOW that names it, once per picture, and never read twice. */
    private static void artwork() throws Exception {
        Object first = new Object();
        Object second = new Object();
        Fakes.Platform platform = artworkPlatform(first, second);
        Fakes.Sink sink = new Fakes.Sink();
        Bridge bridge = bridge(platform, sink);
        platform.current = Fakes.withKey(Fakes.snapshot(3, 0, "Song"), first);
        bridge.step(0);
        Check.equal(Arrays.asList(HELLO, ARTWORK, NOW), sink.types(), "HELLO, ARTWORK, NOW");
        Map<String, String> art = sink.decoded(1);
        Check.equal("8", art.get("width"), "the picture's width");
        Check.equal(art.get("id"), sink.decoded(2).get("artwork"), "the NOW names the ARTWORK's id");
        sink.clear();
        platform.current = Fakes.withKey(Fakes.snapshot(3, 0, "Song 2"), first);
        bridge.poke();
        bridge.step(300);
        Check.equal(Arrays.asList(NOW), sink.types(), "the same picture is not sent again");
        Check.equal(art.get("id"), sink.decoded(0).get("artwork"), "and the NOW names it");
        Check.equal(1, platform.artworkLoads, "and is read once");
        sink.clear();
        // Another picture within a second of the last waits, and the NOW names none until it may go.
        platform.current = Fakes.withKey(Fakes.snapshot(3, 0, "Song 3"), second);
        bridge.poke();
        long wake = bridge.step(600);
        Check.equal(Arrays.asList(NOW), sink.types(), "a picture that must wait goes without");
        Check.equal("0", sink.decoded(0).get("artwork"), "its NOW names none");
        Check.equal(1000L, wake, "and the bridge asks to be called when the picture may go");
        sink.clear();
        wake = bridge.step(1000);
        Check.equal(Arrays.asList(ARTWORK, NOW), sink.types(), "then the ARTWORK, then the NOW that names it");
        Check.equal(sink.decoded(0).get("id"), sink.decoded(1).get("artwork"), "which is the new picture's id");
        Check.isTrue(!sink.decoded(0).get("id").equals(art.get("id")), "another picture, another id");
        Check.equal(2, platform.artworkLoads, "two pictures were read");
        sink.clear();
        // Back to the first: it is sent again (the host keeps the last only), but not before a second has passed.
        platform.current = Fakes.withKey(Fakes.snapshot(3, 0, "Song 3"), first);
        bridge.poke();
        bridge.step(1300);
        Check.equal(Arrays.asList(NOW), sink.types(), "a picture sent less than a second ago waits");
        bridge.step(2000);
        Check.equal(Arrays.asList(NOW, ARTWORK, NOW), sink.types(), "and goes after it");
        // No key, no picture; the host keeps the last ARTWORK, and the NOW names none.
        sink.clear();
        platform.current = Fakes.snapshot(3, 0, "Song 3");
        bridge.poke();
        bridge.step(2300);
        Check.equal(Arrays.asList(NOW), sink.types(), "no picture is a NOW");
        Check.equal("0", sink.decoded(0).get("artwork"), "that names none");
        sink.clear();
        platform.current = Fakes.withKey(Fakes.snapshot(3, 0, "Song 3"), first);
        bridge.poke();
        bridge.step(2600);
        Check.equal(Arrays.asList(NOW), sink.types(), "the picture the host still holds is not sent again");
        Check.equal(art.get("id"), sink.decoded(0).get("artwork"), "its NOW names it");
    }

    /** No more than 4 MiB of pictures in any minute, and one a second. */
    private static void artworkBudget() throws Exception {
        Object[] keys = new Object[6];
        for (int i = 0; i < keys.length; i++) {
            keys[i] = new Object();
        }
        Fakes.Platform platform = new Fakes.Platform();
        for (int i = 0; i < keys.length; i++) {
            platform.pictures.put(keys[i], Fakes.solid(512, 512, 0xFF000000 | (i + 1) * 0x0F0F0F));
        }
        Fakes.Sink sink = new Fakes.Sink();
        Bridge bridge = bridge(platform, sink);
        // A different picture every second for four minutes; the bridge is called every 250 ms.
        java.util.List<Long> times = new java.util.ArrayList<>();
        for (long time = 0; time <= 240_000; time += 250) {
            if (time % 1000 == 0) {
                platform.current = Fakes.withKey(Fakes.snapshot(3, time, "Song " + time), keys[(int) ((time / 1000) % keys.length)]);
                bridge.poke();
            }
            int before = sink.frames.size();
            bridge.step(time);
            for (int i = before; i < sink.frames.size(); i++) {
                if (sink.type(i) == ARTWORK) {
                    Check.equal(Protocol.MAX_ARTWORK_PAYLOAD, sink.frames.get(i).length - 8, "a picture of the largest size");
                    times.add(time);
                }
            }
        }
        Check.isTrue(times.size() >= 10, "pictures went out all the same: " + times.size());
        for (int i = 1; i < times.size(); i++) {
            Check.isTrue(times.get(i) - times.get(i - 1) >= 1000, "a picture at most once a second: " + times.get(i - 1) + ", " + times.get(i));
        }
        for (int i = 0; i < times.size(); i++) {
            long inWindow = 0;
            for (int j = 0; j <= i; j++) {
                if (times.get(j) > times.get(i) - 60_000) {
                    inWindow += Protocol.MAX_ARTWORK_PAYLOAD;
                }
            }
            Check.isTrue(inWindow <= Protocol.ARTWORK_BYTES_PER_MINUTE, "at most 4 MiB of pictures in 60 s at " + times.get(i));
        }
        Check.isTrue(times.get(0) == 0 && times.get(1) == 1000 && times.get(2) == 2000, "the first three go at once, a second apart: " + times);
        Check.equal(60_000L, (long) times.get(3), "the fourth waits until the first leaves the minute: " + times);
    }

    /** A picture that cannot be read, or is not worth reading, is no picture; it is not tried again. */
    private static void artworkFailures() throws Exception {
        for (int problem = 0; problem < 5; problem++) {
            Object key = new Object();
            Fakes.Platform platform = new Fakes.Platform();
            Fakes.Sink sink = new Fakes.Sink();
            if (problem == 0) {
                platform.artworkProblem = new IllegalStateException("recycled");
            } else if (problem == 1) {
                platform.artworkProblem = new OutOfMemoryError("a huge bitmap");
            } else if (problem == 2) {
                // The platform has no picture for the key: null.
            } else if (problem == 3) {
                platform.pictures.put(key, Fakes.solid(4097, 1, 0xFF000000));
            } else {
                platform.pictures.put(key, Fakes.solid(0, 0, 0xFF000000));
            }
            Bridge bridge = bridge(platform, sink);
            platform.current = Fakes.withKey(Fakes.snapshot(3, 0, "Song"), key);
            bridge.step(0);
            Check.equal(Arrays.asList(HELLO, NOW), sink.types(), "no ARTWORK for failure " + problem);
            Check.equal("0", sink.decoded(1).get("artwork"), "the NOW names none for failure " + problem);
            platform.current = Fakes.withKey(Fakes.snapshot(3, 0, "Song 2"), key);
            bridge.poke();
            bridge.step(300);
            Check.equal(1, platform.artworkLoads, "a picture that failed is not read again: failure " + problem);
        }
    }

    private static void commands() throws Exception {
        Fakes.Platform platform = new Fakes.Platform();
        Fakes.Sink sink = new Fakes.Sink();
        Bridge bridge = bridge(platform, sink);
        platform.current = Fakes.snapshot(3, 0, "Song");
        bridge.step(0);
        sink.clear();
        long now = 10_000;
        // [op, argument, package, expected status, expected dispatch]
        Object[][] table = {
            {Protocol.OP_PLAY, 0L, Fakes.PACKAGE, Protocol.STATUS_SENT, "1:0:" + Fakes.PACKAGE},
            {Protocol.OP_PAUSE, 0L, Fakes.PACKAGE, Protocol.STATUS_SENT, "2:0:" + Fakes.PACKAGE},
            {Protocol.OP_TOGGLE, 0L, Fakes.PACKAGE, Protocol.STATUS_SENT, "2:0:" + Fakes.PACKAGE},
            {Protocol.OP_NEXT, 0L, Fakes.PACKAGE, Protocol.STATUS_SENT, "4:0:" + Fakes.PACKAGE},
            {Protocol.OP_PREVIOUS, 0L, Fakes.PACKAGE, Protocol.STATUS_SENT, "5:0:" + Fakes.PACKAGE},
            {Protocol.OP_SEEK, 95_000L, Fakes.PACKAGE, Protocol.STATUS_SENT, "6:95000:" + Fakes.PACKAGE},
            {Protocol.OP_SEEK, 0L, Fakes.PACKAGE, Protocol.STATUS_SENT, "6:0:" + Fakes.PACKAGE},
            {Protocol.OP_SEEK, Protocol.MAX_MS, Fakes.PACKAGE, Protocol.STATUS_SENT, "6:" + Protocol.MAX_MS + ":" + Fakes.PACKAGE},
            {Protocol.OP_SKIP_FORWARD, 0L, Fakes.PACKAGE, Protocol.STATUS_SENT, "7:0:" + Fakes.PACKAGE},
            {Protocol.OP_SKIP_BACKWARD, 0L, Fakes.PACKAGE, Protocol.STATUS_SENT, "8:0:" + Fakes.PACKAGE},
            {Protocol.OP_STOP, 0L, Fakes.PACKAGE, Protocol.STATUS_SENT, "9:0:" + Fakes.PACKAGE},
            {Protocol.OP_SEEK, -1L, Fakes.PACKAGE, Protocol.STATUS_FAILED, null},
            {Protocol.OP_SEEK, Protocol.MAX_MS + 1, Fakes.PACKAGE, Protocol.STATUS_FAILED, null},
            {0, 0L, Fakes.PACKAGE, Protocol.STATUS_NOT_SUPPORTED, null},
            {10, 0L, Fakes.PACKAGE, Protocol.STATUS_NOT_SUPPORTED, null},
            {200, 0L, Fakes.PACKAGE, Protocol.STATUS_NOT_SUPPORTED, null},
            {Protocol.OP_PLAY, 0L, "org.example.other", Protocol.STATUS_NO_SUCH_SESSION, null},
            {Protocol.OP_PLAY, 0L, "not a package", Protocol.STATUS_NO_SUCH_SESSION, null},
            {Protocol.OP_PLAY, 0L, "", Protocol.STATUS_NO_SUCH_SESSION, null},
        };
        long id = 100;
        for (Object[] row : table) {
            sink.clear();
            platform.dispatched.clear();
            now += 1000;
            bridge.command(command(id, (Integer) row[0], (Long) row[1], (String) row[2]), now);
            Check.equal(RESULT, sink.type(0), "a RESULT answers");
            Map<String, String> result = sink.decoded(0);
            Check.equal(String.valueOf(id), result.get("id"), "with the command's id: " + Arrays.toString(row));
            Check.equal(String.valueOf(row[3]), result.get("status"), "the status of " + Arrays.toString(row));
            Check.equal(row[4] == null ? "[]" : "[" + row[4] + "]", platform.dispatched.toString(),
                    "what reaches the session for " + Arrays.toString(row));
            id++;
        }
        // The toggle follows the state the session is in now.
        platform.current = Fakes.snapshot(2, 0, "Song");
        platform.dispatched.clear();
        now += 1000;
        bridge.command(command(500, Protocol.OP_TOGGLE, 0, Fakes.PACKAGE), now);
        Check.equal("[1:0:" + Fakes.PACKAGE + "]", platform.dispatched.toString(), "a paused session is played");
        for (int state : new int[] {3, 4, 5, 6, 8, 9, 10, 11}) {
            platform.current = Fakes.snapshot(state, 0, "Song");
            platform.dispatched.clear();
            now += 1000;
            bridge.command(command(501, Protocol.OP_TOGGLE, 0, Fakes.PACKAGE), now);
            Check.equal("[2:0:" + Fakes.PACKAGE + "]", platform.dispatched.toString(), "a session in state " + state + " is paused");
        }
        // The action the session does not offer: not supported, and nothing reaches it.
        long[][] offers = {
            {Protocol.OP_PLAY, 4 | 512}, {Protocol.OP_PAUSE, 2 | 512}, {Protocol.OP_NEXT, 32}, {Protocol.OP_PREVIOUS, 16},
            {Protocol.OP_SEEK, 256}, {Protocol.OP_SKIP_FORWARD, 64}, {Protocol.OP_SKIP_BACKWARD, 8}, {Protocol.OP_STOP, 1},
        };
        for (long[] offer : offers) {
            int op = (int) offer[0];
            long mask = offer[1];
            for (long actions : new long[] {0, Long.lowestOneBit(mask), mask & ~Long.lowestOneBit(mask), Fakes.ALL_ACTIONS & ~mask,
                    1L << 20, -1L}) {
                platform.current = Fakes.withActions(Fakes.snapshot(2, 0, "Song"), actions);
                platform.dispatched.clear();
                sink.clear();
                now += 1000;
                bridge.command(command(600, op, 1000, Fakes.PACKAGE), now);
                boolean offered = (actions & mask) != 0;
                Check.equal(offered ? "0" : "2", sink.decoded(0).get("status"),
                        "op " + op + " with actions " + actions + (offered ? " is sent" : " is not supported"));
                Check.equal(offered ? 1 : 0, platform.dispatched.size(), "and reaches the session or not: op " + op + " " + actions);
            }
        }
        // The toggle needs the action of the op it turns into.
        platform.current = Fakes.withActions(Fakes.snapshot(3, 0, "Song"), 4);
        sink.clear();
        now += 1000;
        bridge.command(command(650, Protocol.OP_TOGGLE, 0, Fakes.PACKAGE), now);
        Check.equal("2", sink.decoded(0).get("status"), "a playing session that offers only PLAY cannot be toggled");
        // The platform fails.
        platform.current = Fakes.snapshot(3, 0, "Song");
        platform.dispatchThrows = true;
        sink.clear();
        now += 1000;
        bridge.command(command(700, Protocol.OP_PLAY, 0, Fakes.PACKAGE), now);
        Check.equal("3", sink.decoded(0).get("status"), "a session that fails the call is a failure");
        platform.dispatchThrows = false;
        platform.dispatchStatus = Protocol.STATUS_FAILED;
        now += 1000;
        sink.clear();
        bridge.command(command(701, Protocol.OP_PLAY, 0, Fakes.PACKAGE), now);
        Check.equal("3", sink.decoded(0).get("status"), "and a call that says failed");
        platform.dispatchStatus = 77;
        now += 1000;
        sink.clear();
        bridge.command(command(702, Protocol.OP_PLAY, 0, Fakes.PACKAGE), now);
        Check.equal("3", sink.decoded(0).get("status"), "and any status but sent");
        platform.dispatchStatus = Protocol.STATUS_SENT;
        platform.failReads = true;
        now += 1000;
        sink.clear();
        bridge.command(command(703, Protocol.OP_PLAY, 0, Fakes.PACKAGE), now);
        Check.equal("3", sink.decoded(0).get("status"), "a platform that cannot be read is a failure");
        platform.failReads = false;
        // No session at all.
        platform.current = null;
        now += 1000;
        sink.clear();
        bridge.command(command(704, Protocol.OP_PLAY, 0, Fakes.PACKAGE), now);
        Check.equal("1", sink.decoded(0).get("status"), "no session: no such session");
        // A command makes the bridge look again at once (the state will have changed).
        platform.current = Fakes.snapshot(3, 0, "Song");
        Fakes.Platform fresh = new Fakes.Platform();
        Fakes.Sink freshSink = new Fakes.Sink();
        Bridge freshBridge = bridge(fresh, freshSink);
        fresh.current = Fakes.snapshot(3, 0, "Song");
        freshBridge.step(0);
        freshSink.clear();
        fresh.current = Fakes.snapshot(2, 0, "Song");
        freshBridge.command(command(1, Protocol.OP_PAUSE, 0, Fakes.PACKAGE), 400);
        Check.equal(Arrays.asList(RESULT), freshSink.types(), "the RESULT is written at once");
        freshBridge.step(400);
        Check.equal(Arrays.asList(RESULT, NOW), freshSink.types(), "and the new state follows");
    }

    /** At most 8 commands carried out in any second. */
    private static void commandRate() throws Exception {
        Fakes.Platform platform = new Fakes.Platform();
        Fakes.Sink sink = new Fakes.Sink();
        Bridge bridge = bridge(platform, sink);
        platform.current = Fakes.snapshot(3, 0, "Song");
        bridge.step(0);
        sink.clear();
        int sent = 0;
        for (int i = 0; i < 20; i++) {
            bridge.command(command(i, Protocol.OP_NEXT, 0, Fakes.PACKAGE), 5000 + i * 10);
        }
        for (int i = 0; i < 20; i++) {
            if (sink.decoded(i).get("status").equals("0")) {
                sent++;
            } else {
                Check.equal("3", sink.decoded(i).get("status"), "the rest fail");
            }
        }
        Check.equal(8, sent, "eight in the first second");
        Check.equal(8, platform.dispatched.size(), "and no more reached the session");
        sink.clear();
        bridge.command(command(100, Protocol.OP_NEXT, 0, Fakes.PACKAGE), 5999);
        Check.equal("3", sink.decoded(0).get("status"), "a second after the first is not yet a second after the eighth");
        sink.clear();
        bridge.command(command(101, Protocol.OP_NEXT, 0, Fakes.PACKAGE), 6000);
        Check.equal("0", sink.decoded(0).get("status"), "the window moves on: one place is free a second after the first");
        sink.clear();
        bridge.command(command(102, Protocol.OP_NEXT, 0, Fakes.PACKAGE), 6000);
        Check.equal("3", sink.decoded(0).get("status"), "and only one");
        // A flood of commands reaches the platform at most 8 times in a second, whatever they say.
        platform.reads = 0;
        for (int i = 0; i < 100; i++) {
            bridge.command(command(i, 200, 0, Fakes.PACKAGE), 20_000);
        }
        Check.isTrue(platform.reads == 0, "an unknown op never reads the platform");
        for (int i = 0; i < 100; i++) {
            bridge.command(command(i, Protocol.OP_PLAY, 0, Fakes.PACKAGE), 30_000);
        }
        Check.isTrue(platform.reads <= 8, "a flood reads the platform at most 8 times in a second: " + platform.reads);
    }

    /** A platform that fails is retried, and the tool ends only when it keeps failing. */
    private static void failures() throws Exception {
        Fakes.Platform platform = new Fakes.Platform();
        Fakes.Sink sink = new Fakes.Sink();
        Bridge bridge = bridge(platform, sink);
        platform.failReads = true;
        long wake = bridge.step(0);
        Check.equal(1000L, wake, "a failed read is tried again in a second");
        Check.equal(Arrays.asList(HELLO), sink.types(), "and writes only HELLO");
        platform.current = Fakes.snapshot(3, 0, "Song");
        platform.failReads = false;
        bridge.step(1000);
        Check.equal(Arrays.asList(HELLO, NOW), sink.types(), "the retry succeeds");
        Fakes.Platform dead = new Fakes.Platform();
        dead.failReads = true;
        Bridge deadBridge = bridge(dead, new Fakes.Sink());
        long at = 0;
        boolean fatal = false;
        for (int i = 0; i < Bridge.MAX_READ_FAILURES + 2 && !fatal; i++) {
            try {
                at = deadBridge.step(at);
            } catch (Bridge.FatalException problem) {
                fatal = true;
            }
        }
        Check.isTrue(fatal, "a platform that keeps failing ends the tool");
        Check.equal(Bridge.MAX_READ_FAILURES, dead.reads, "after exactly that many reads");
        // A success in between resets the count.
        Fakes.Platform flaky = new Fakes.Platform();
        Bridge flakyBridge = bridge(flaky, new Fakes.Sink());
        flaky.current = Fakes.snapshot(3, 0, "Song");
        long t = 0;
        for (int round = 0; round < 10; round++) {
            flaky.failReads = true;
            for (int i = 0; i < Bridge.MAX_READ_FAILURES - 1; i++) {
                flakyBridge.poke();
                t += 1000;
                flakyBridge.step(t);
            }
            flaky.failReads = false;
            flakyBridge.poke();
            t += 1000;
            flakyBridge.step(t);
        }
        // A broken output ends the tool at once.
        Fakes.Sink broken = new Fakes.Sink();
        broken.fail = true;
        Check.throwsA(IOException.class, () -> bridge(new Fakes.Platform(), broken).step(0), "a write that fails is the caller's");
    }
}
