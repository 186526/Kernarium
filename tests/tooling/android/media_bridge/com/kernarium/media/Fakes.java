// SPDX-License-Identifier: GPL-2.0-or-later
package com.kernarium.media;

import java.io.IOException;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/** A scripted platform, and a sink that keeps the frames. */
final class Fakes {
    private Fakes() {}

    static final String PACKAGE = "org.example.player";
    /** PLAY, PAUSE, SKIP_TO_PREVIOUS, SKIP_TO_NEXT, FAST_FORWARD, REWIND, STOP, SEEK_TO, PLAY_PAUSE. */
    static final long ALL_ACTIONS = 1 | 2 | 4 | 8 | 16 | 32 | 64 | 256 | 512;

    /** What the platform says now; the test changes the fields between steps. */
    static final class Platform implements Bridge.Platform {
        volatile Snapshot current;
        volatile boolean failReads;
        /** While set, read() waits for it to be released: the tool's loop is busy in the platform. */
        volatile java.util.concurrent.CountDownLatch gate;
        volatile int reads;
        int artworkLoads;
        final Map<Object, PixelSource> pictures = new HashMap<>();
        Throwable artworkProblem;
        final List<String> dispatched = new ArrayList<>();
        int dispatchStatus = Protocol.STATUS_SENT;
        boolean dispatchThrows;

        @Override
        public Snapshot read() {
            java.util.concurrent.CountDownLatch wait = gate;
            if (wait != null) {
                try {
                    wait.await();
                } catch (InterruptedException problem) {
                    Thread.currentThread().interrupt();
                }
            }
            reads++;
            if (failReads) {
                throw new IllegalStateException("the media service is gone");
            }
            return current;
        }

        @Override
        public PixelSource loadArtwork(Object key) throws Exception {
            artworkLoads++;
            if (artworkProblem instanceof Exception) {
                throw (Exception) artworkProblem;
            }
            if (artworkProblem instanceof Error) {
                throw (Error) artworkProblem;
            }
            return pictures.get(key);
        }

        @Override
        public int dispatch(Snapshot session, int op, long argumentMs) {
            if (dispatchThrows) {
                throw new IllegalStateException("the session is gone");
            }
            dispatched.add(op + ":" + argumentMs + ":" + session.packageName);
            return dispatchStatus;
        }
    }

    /** The frames written, in order. */
    static final class Sink implements Bridge.Sink {
        final List<byte[]> frames = new ArrayList<>();
        boolean fail;

        @Override
        public void write(byte[] frame) throws IOException {
            if (fail) {
                throw new IOException("broken pipe");
            }
            frames.add(frame);
        }

        int type(int index) {
            return frames.get(index)[2] & 0xFF;
        }

        List<Integer> types() {
            List<Integer> types = new ArrayList<>();
            for (int i = 0; i < frames.size(); i++) {
                types.add(type(i));
            }
            return types;
        }

        Map<String, String> decoded(int index) throws IOException {
            return FrameDecoder.decode(frames.get(index), 1);
        }

        void clear() {
            frames.clear();
        }
    }

    static Snapshot snapshot(int state, long position, String title) {
        return new Snapshot(PACKAGE, state, position, state == 3 ? 1f : 0f, ALL_ACTIONS, 1, 2, 1, title, "Artist", "Album",
                200000, null, "handle");
    }

    static Snapshot withKey(Snapshot base, Object key) {
        return new Snapshot(base.packageName, base.state, base.positionMs, base.speed, base.actions, base.usage,
                base.contentType, base.playbackType, new String(base.title, java.nio.charset.StandardCharsets.UTF_8),
                new String(base.artist, java.nio.charset.StandardCharsets.UTF_8),
                new String(base.album, java.nio.charset.StandardCharsets.UTF_8), base.durationMs, key, base.handle);
    }

    static Snapshot withActions(Snapshot base, long actions) {
        return new Snapshot(base.packageName, base.state, base.positionMs, base.speed, actions, base.usage,
                base.contentType, base.playbackType, new String(base.title, java.nio.charset.StandardCharsets.UTF_8),
                "", "", base.durationMs, base.artworkKey, base.handle);
    }

    /** A picture of one colour. */
    static PixelSource solid(int width, int height, int argb) {
        return new PixelSource() {
            @Override
            public int width() {
                return width;
            }

            @Override
            public int height() {
                return height;
            }

            @Override
            public void readRow(int y, int[] row) {
                java.util.Arrays.fill(row, 0, width, argb);
            }
        };
    }
}
