// SPDX-License-Identifier: Apache-2.0
package com.kernarium.media;

import java.io.IOException;
import java.util.ArrayDeque;

/**
 * What the tool does with the platform's media sessions and the host's commands, as a machine
 * with no thread, no clock of its own and no platform class: the caller says what happened and
 * what time it is. {@link Runner} drives it on Android; the JVM tests drive it with a script.
 *
 * <p>The host is told the whole state of one session in every NOW, never a difference. The tool
 * reads the platform at most every {@link Protocol#MIN_INTERVAL_MS}, sends a NOW only when
 * something the host shows or acts on changed (the position only when it jumped), and sends no
 * picture more often than {@link Protocol#ARTWORK_INTERVAL_MS} or in more than
 * {@link Protocol#ARTWORK_BYTES_PER_MINUTE} bytes a minute. So whatever an application does with its
 * session, the stream carries a bounded number of bounded frames.
 *
 * <p>Order on the stream: HELLO first, then the first NOW at once; an ARTWORK always comes right
 * before the NOW that names it, and the host keeps the last ARTWORK it took until the stream ends,
 * so a NOW names that picture or none. A RESULT follows its command as soon as the command was
 * carried out or refused. One instance is not thread safe.
 */
final class Bridge {
    /** The platform's media sessions, as the tool needs them. */
    interface Platform {
        /** The session that the host is told about as it is now, or null when none qualifies. */
        Snapshot read() throws Exception;

        /** The picture that {@code key} (from a snapshot) names, or null when it cannot be read. */
        PixelSource loadArtwork(Object key) throws Exception;

        /**
         * Asks the session of {@code session} to do {@code op} (never {@link Protocol#OP_TOGGLE}:
         * the tool has chosen play or pause). Returns {@link Protocol#STATUS_SENT} or
         * {@link Protocol#STATUS_FAILED}.
         */
        int dispatch(Snapshot session, int op, long argumentMs) throws Exception;
    }

    /** Where frames go; one call writes one whole frame. */
    interface Sink {
        void write(byte[] frame) throws IOException;
    }

    /** The platform kept failing: the tool cannot do its job, and the host should start it again. */
    static final class FatalException extends Exception {
        private static final long serialVersionUID = 1L;

        FatalException(String message, Throwable cause) {
            super(message, cause);
        }
    }

    /** The time returned by {@link #step} when nothing is waiting on time. */
    static final long NEVER = Long.MAX_VALUE;
    /** How many reads in a row may fail before the tool ends. */
    static final int MAX_READ_FAILURES = 5;
    /** How long after a failed read the next one is tried. */
    static final long READ_RETRY_MS = 1000;

    // Required PlaybackState actions of each operation (PlaybackState.ACTION_*).
    private static final long ACTION_STOP = 1L << 0;
    private static final long ACTION_PAUSE = 1L << 1;
    private static final long ACTION_PLAY = 1L << 2;
    private static final long ACTION_REWIND = 1L << 3;
    private static final long ACTION_SKIP_TO_PREVIOUS = 1L << 4;
    private static final long ACTION_SKIP_TO_NEXT = 1L << 5;
    private static final long ACTION_FAST_FORWARD = 1L << 6;
    private static final long ACTION_SEEK_TO = 1L << 8;
    private static final long ACTION_PLAY_PAUSE = 1L << 9;

    private final Platform platform;
    private final Sink sink;
    private final int version;

    private boolean started;
    private boolean dirty;
    private long lastReadAt = -1;
    private long rereadAt = NEVER;
    private long retryAt = NEVER;
    private long artworkRetryAt = NEVER;
    private int failures;

    private long serial;
    private boolean sentAny;
    private boolean sentPresent;
    private Snapshot sentSnapshot;
    private long sentAt;
    private long sentArtworkId;

    private Object cachedKey;
    private Artwork cachedArtwork;
    private long lastArtworkId;
    private long lastArtworkAt = -1;
    private final ArrayDeque<long[]> artworkWindow = new ArrayDeque<>();

    private final ArrayDeque<Long> commandTimes = new ArrayDeque<>();

    Bridge(Platform platform, Sink sink, int version) {
        this.platform = platform;
        this.sink = sink;
        this.version = version;
    }

    /** Something changed in the platform's sessions (any callback); the next step reads again. */
    void poke() {
        dirty = true;
    }

    /**
     * Does whatever is due at {@code now}: HELLO and the first read at the start, a read that a
     * poke or a timer asked for, and the NOW and ARTWORK that follow from it.
     *
     * @return the time at which to call again, or {@link #NEVER} to wait for a poke or a command
     */
    long step(long now) throws IOException, FatalException {
        if (!started) {
            started = true;
            sink.write(Frames.hello(version));
            dirty = true;
        }
        boolean wanted = dirty || now >= rereadAt || now >= retryAt || now >= artworkRetryAt;
        if (wanted) {
            long due = lastReadAt < 0 ? now : lastReadAt + Protocol.MIN_INTERVAL_MS;
            if (now < due) {
                return due;
            }
            readAndSend(now);
        }
        return Math.min(rereadAt, Math.min(retryAt, artworkRetryAt));
    }

    private void readAndSend(long now) throws IOException, FatalException {
        lastReadAt = now;
        dirty = false;
        rereadAt = NEVER;
        retryAt = NEVER;
        artworkRetryAt = NEVER;
        Snapshot snapshot;
        try {
            snapshot = platform.read();
            failures = 0;
        } catch (Exception problem) {
            if (++failures >= MAX_READ_FAILURES) {
                throw new FatalException("the media sessions cannot be read", problem);
            }
            retryAt = now + READ_RETRY_MS;
            return;
        }
        if (snapshot == null) {
            if (!sentAny || sentPresent) {
                sink.write(Frames.nowAbsent(nextSerial()));
                sentAny = true;
                sentPresent = false;
                sentSnapshot = null;
                sentAt = now;
                sentArtworkId = 0;
            }
            return;
        }
        if (snapshot.isPlaying()) {
            rereadAt = now + Protocol.REREAD_PLAYING_MS;
        }
        Artwork artwork = snapshot.artworkKey == null ? null : artworkFor(snapshot.artworkKey);
        long artworkId = artwork == null ? 0 : artwork.id;
        boolean sendArtwork = false;
        if (artworkId != 0 && artworkId != lastArtworkId) {
            long allowedAt = artworkAllowedAt(now, artwork.payloadBytes());
            if (allowedAt <= now) {
                sendArtwork = true;
            } else {
                // Over the budget: the host shows the application's icon until the picture may go.
                artworkId = 0;
                artworkRetryAt = allowedAt;
            }
        }
        if (sentAny && sentPresent && !differs(snapshot, artworkId, now)) {
            return;
        }
        if (sendArtwork) {
            sink.write(Frames.artwork(artwork.id, artwork.width, artwork.height, artwork.rgba));
            lastArtworkId = artwork.id;
            lastArtworkAt = now;
            artworkWindow.addLast(new long[] {now, artwork.payloadBytes()});
        }
        sink.write(Frames.now(nextSerial(), snapshot, artworkId));
        sentAny = true;
        sentPresent = true;
        sentSnapshot = snapshot;
        sentAt = now;
        sentArtworkId = artworkId;
    }

    private long nextSerial() {
        return (serial++) & 0xFFFFFFFFL;
    }

    /** Whether the host would learn something from a NOW for this reading. */
    private boolean differs(Snapshot now, long artworkId, long at) {
        if (artworkId != sentArtworkId || !now.sameFacts(sentSnapshot)) {
            return true;
        }
        long was = sentSnapshot.positionMs;
        if (now.positionMs < 0 || was < 0) {
            return now.positionMs != was;
        }
        long expected = was;
        if (sentSnapshot.advances()) {
            expected += (long) ((at - sentAt) * (double) sentSnapshot.speed);
        }
        return Math.abs(now.positionMs - expected) > Protocol.SEEK_TOLERANCE_MS;
    }

    private Artwork artworkFor(Object key) {
        if (key.equals(cachedKey)) {
            return cachedArtwork;
        }
        cachedKey = key;
        cachedArtwork = null;
        try {
            PixelSource source = platform.loadArtwork(key);
            if (source != null) {
                cachedArtwork = Artwork.from(source);
            }
        } catch (Exception | OutOfMemoryError problem) {
            cachedArtwork = null;
        }
        return cachedArtwork;
    }

    /** The earliest time at or after {@code now} at which a picture of this size may be sent. */
    private long artworkAllowedAt(long now, long bytes) {
        long at = now;
        if (lastArtworkAt >= 0) {
            at = Math.max(at, lastArtworkAt + Protocol.ARTWORK_INTERVAL_MS);
        }
        while (!artworkWindow.isEmpty() && artworkWindow.peekFirst()[0] + 60_000 <= now) {
            artworkWindow.removeFirst();
        }
        long total = bytes;
        for (long[] entry : artworkWindow) {
            total += entry[1];
        }
        for (long[] entry : artworkWindow) {
            if (total <= Protocol.ARTWORK_BYTES_PER_MINUTE) {
                break;
            }
            at = Math.max(at, entry[0] + 60_000);
            total -= entry[1];
        }
        return at;
    }

    /**
     * Carries out one command of the host and answers it with a RESULT. At most
     * {@link Protocol#COMMANDS_PER_SECOND} are carried out in any second; the others fail at once.
     */
    void command(Command command, long now) throws IOException {
        sink.write(Frames.result(command.id, execute(command, now)));
        dirty = true;
    }

    private int execute(Command command, long now) {
        while (!commandTimes.isEmpty() && commandTimes.peekFirst() + 1000 <= now) {
            commandTimes.removeFirst();
        }
        if (commandTimes.size() >= Protocol.COMMANDS_PER_SECOND) {
            return Protocol.STATUS_FAILED;
        }
        commandTimes.addLast(now);
        if (command.op < Protocol.OP_PLAY || command.op > Protocol.OP_STOP) {
            return Protocol.STATUS_NOT_SUPPORTED;
        }
        if (command.op == Protocol.OP_SEEK && (command.argumentMs < 0 || command.argumentMs > Protocol.MAX_MS)) {
            return Protocol.STATUS_FAILED;
        }
        if (!Protocol.isPackageName(command.packageName)) {
            return Protocol.STATUS_NO_SUCH_SESSION;
        }
        Snapshot session;
        try {
            session = platform.read();
        } catch (Exception problem) {
            return Protocol.STATUS_FAILED;
        }
        if (session == null || !session.packageName.equals(command.packageName)) {
            return Protocol.STATUS_NO_SUCH_SESSION;
        }
        int op = command.op;
        if (op == Protocol.OP_TOGGLE) {
            op = session.isPlaying() ? Protocol.OP_PAUSE : Protocol.OP_PLAY;
        }
        if ((session.actions & requiredActions(op)) == 0) {
            return Protocol.STATUS_NOT_SUPPORTED;
        }
        try {
            return platform.dispatch(session, op, command.argumentMs) == Protocol.STATUS_SENT
                    ? Protocol.STATUS_SENT : Protocol.STATUS_FAILED;
        } catch (Exception problem) {
            return Protocol.STATUS_FAILED;
        }
    }

    /** The actions of which the session must offer at least one for the operation to be sent. */
    static long requiredActions(int op) {
        switch (op) {
            case Protocol.OP_PLAY:
                return ACTION_PLAY | ACTION_PLAY_PAUSE;
            case Protocol.OP_PAUSE:
                return ACTION_PAUSE | ACTION_PLAY_PAUSE;
            case Protocol.OP_NEXT:
                return ACTION_SKIP_TO_NEXT;
            case Protocol.OP_PREVIOUS:
                return ACTION_SKIP_TO_PREVIOUS;
            case Protocol.OP_SEEK:
                return ACTION_SEEK_TO;
            case Protocol.OP_SKIP_FORWARD:
                return ACTION_FAST_FORWARD;
            case Protocol.OP_SKIP_BACKWARD:
                return ACTION_REWIND;
            case Protocol.OP_STOP:
                return ACTION_STOP;
            default:
                return 0;
        }
    }
}
