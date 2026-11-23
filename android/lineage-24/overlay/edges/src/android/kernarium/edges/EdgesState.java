// SPDX-License-Identifier: Apache-2.0
package android.kernarium.edges;

import java.util.HashMap;
import java.util.Map;

/**
 * The helper's durable state, kept in device-protected storage: the slot that is in force and the body it was built
 * from, the previous slot, the trial of a shape that may not have finished, the quarantine of bodies that failed, the
 * times of its commits (each tied to the boot it was taken in) and the request it last answered.
 *
 * <p>The state is a key-value store whose {@link Store#commit} is all or nothing and says whether it reached
 * storage. A trial is written before the overlay is enabled, in the same write that counts its commits, so that a
 * crash leaves what reconciliation needs and the churn limit never misses a commit.
 */
final class EdgesState {
    /** All-or-nothing writes: a null value removes the key. Returns whether the write reached storage. */
    interface Store {
        String get(String key);

        boolean commit(Map<String, String> updates);

        /** Whether the storage holds a record that could not be read, which is not the same as holding none. */
        default boolean unreadable() {
            return false;
        }
    }

    /** A shape being put in force: written before the enable, cleared when it is promoted or rolled back. */
    static final class Trial {
        final String candidate;
        final String body;
        final String id;
        /** The slot that was in force and its body, or null for none. */
        final String previous;
        final String previousBody;

        Trial(String candidate, String body, String id, String previous, String previousBody) {
            this.candidate = candidate;
            this.body = body;
            this.id = id;
            this.previous = previous;
            this.previousBody = previousBody;
        }
    }

    /** The commits that change the enabled shape in a rolling window of this length are counted. */
    static final long CHURN_WINDOW_MILLIS = 10L * 60 * 1000;

    private static final String GOOD_SLOT = "good.slot";
    private static final String GOOD_BODY = "good.body";
    private static final String PREVIOUS_SLOT = "previous.slot";
    private static final String TRIAL_CANDIDATE = "trial.candidate";
    private static final String TRIAL_BODY = "trial.body";
    private static final String TRIAL_ID = "trial.id";
    private static final String TRIAL_PREVIOUS = "trial.previous";
    private static final String TRIAL_PREVIOUS_BODY = "trial.previousBody";
    private static final String QUARANTINE = "quarantine.";
    /** The commit times: elapsed milliseconds of one boot, which {@link #TIMES_BOOT} names. */
    private static final String LAST_COMMIT = "times.lastCommit";
    private static final String ACTIVATIONS = "times.activations";
    private static final String TIMES_BOOT = "times.boot";
    /** The request id the helper last answered finally, its answer line and the boot it was answered in. */
    private static final String ANSWERED_ID = "answered.id";
    private static final String ANSWERED_LINE = "answered.line";
    private static final String ANSWERED_BOOT = "answered.boot";

    private final Store store;

    EdgesState(Store store) {
        this.store = store;
    }

    /** The slot in force, or null. */
    String goodSlot() {
        return store.get(GOOD_SLOT);
    }

    /** The canonical body the slot in force was built from, or null when it is not known. */
    String goodBody() {
        return store.get(GOOD_BODY);
    }

    String goodDigest() {
        String body = goodBody();
        return body == null ? null : EdgesRequest.digest(body);
    }

    String previousSlot() {
        return store.get(PREVIOUS_SLOT);
    }

    /** Sets the slot in force (and its body, null when unknown) and the previous slot, in one write. */
    boolean setGood(String slot, String body, String previous) {
        Map<String, String> updates = new HashMap<>();
        updates.put(GOOD_SLOT, slot);
        updates.put(GOOD_BODY, body);
        updates.put(PREVIOUS_SLOT, previous);
        return store.commit(updates);
    }

    Trial trial() {
        String candidate = store.get(TRIAL_CANDIDATE);
        if (candidate == null) {
            return null;
        }
        return new Trial(candidate, store.get(TRIAL_BODY), store.get(TRIAL_ID), store.get(TRIAL_PREVIOUS),
                store.get(TRIAL_PREVIOUS_BODY));
    }

    private static void clearTrialKeys(Map<String, String> updates) {
        updates.put(TRIAL_CANDIDATE, null);
        updates.put(TRIAL_BODY, null);
        updates.put(TRIAL_ID, null);
        updates.put(TRIAL_PREVIOUS, null);
        updates.put(TRIAL_PREVIOUS_BODY, null);
    }

    /**
     * Writes the trial and, in the same write, the two commits it may need: the enable and the rollback that a failed
     * verification or a crash calls for. The caller sends the enable only when this returned true, so that no commit
     * is ever made that the durable count does not hold, and the rollback is always within the limit.
     */
    boolean beginTrial(Trial trial, long now, String boot) {
        Map<String, String> updates = reservation(now, boot, TRIAL_COMMITS);
        updates.put(TRIAL_CANDIDATE, trial.candidate);
        updates.put(TRIAL_BODY, trial.body);
        updates.put(TRIAL_ID, trial.id);
        updates.put(TRIAL_PREVIOUS, trial.previous);
        updates.put(TRIAL_PREVIOUS_BODY, trial.previousBody);
        return store.commit(updates);
    }

    /** A trial whose enable the overlay manager refused: nothing changed, so the trial and its commits go. */
    boolean cancelTrial() {
        Map<String, String> updates = release(TRIAL_COMMITS);
        clearTrialKeys(updates);
        return store.commit(updates);
    }

    /**
     * The candidate becomes the slot in force and the old one the previous slot, and the trial ends, in one write.
     * The rollback it did not need leaves the count.
     */
    boolean promote(String slot, String body, String previous) {
        Map<String, String> updates = release(TRIAL_COMMITS - 1);
        updates.put(GOOD_SLOT, slot);
        updates.put(GOOD_BODY, body);
        updates.put(PREVIOUS_SLOT, previous);
        clearTrialKeys(updates);
        return store.commit(updates);
    }

    /**
     * A trial that failed or did not finish ends: the slot in force is the one the trial replaced (null for none,
     * with its body), and the trial record goes, in one write, so that a crash cannot count one failure twice. With
     * {@code quarantine} the body is quarantined too: the first failure of a body refuses it for the rest of that
     * boot; a second, under the same build fingerprint, until the fingerprint changes.
     */
    boolean abandonTrial(String digest, String fingerprint, String boot, String goodSlot, String goodBody,
            boolean quarantine) {
        Map<String, String> updates = new HashMap<>();
        if (quarantine) {
            quarantine(updates, digest, fingerprint, boot);
        }
        updates.put(GOOD_SLOT, goodSlot);
        updates.put(GOOD_BODY, goodBody);
        updates.put(PREVIOUS_SLOT, null);
        clearTrialKeys(updates);
        return store.commit(updates);
    }

    /**
     * A successful off: no slot is in force, and a trial that is still recorded is superseded, so that the next
     * process start cannot enable a shape after the host was told off. The superseded body is quarantined.
     */
    boolean finishOff(String previous, String quarantinedDigest, String fingerprint, String boot) {
        Map<String, String> updates = new HashMap<>();
        if (quarantinedDigest != null) {
            quarantine(updates, quarantinedDigest, fingerprint, boot);
        }
        updates.put(GOOD_SLOT, null);
        updates.put(GOOD_BODY, null);
        updates.put(PREVIOUS_SLOT, previous);
        clearTrialKeys(updates);
        return store.commit(updates);
    }

    private void quarantine(Map<String, String> updates, String digest, String fingerprint, String boot) {
        int failures = 1;
        String entry = store.get(QUARANTINE + digest);
        if (entry != null) {
            String[] parts = entry.split(",", 3);
            if (parts.length == 3 && parts[1].equals(fingerprint)) {
                failures = parseCount(parts[0]) + 1;
            }
        }
        updates.put(QUARANTINE + digest, failures + "," + fingerprint + "," + boot);
    }

    boolean quarantined(String digest, String fingerprint, String boot) {
        String entry = store.get(QUARANTINE + digest);
        if (entry == null) {
            return false;
        }
        String[] parts = entry.split(",", 3);
        if (parts.length != 3 || !parts[1].equals(fingerprint)) {
            return false;
        }
        return parseCount(parts[0]) >= 2 || parts[2].equals(boot);
    }

    private static int parseCount(String text) {
        try {
            return Integer.parseInt(text);
        } catch (NumberFormatException e) {
            return 0;
        }
    }

    /** The commits one trial may make: the enable and the rollback. */
    static final int TRIAL_COMMITS = 2;

    /**
     * The time of the last commit that changed the enabled shape (elapsed milliseconds of {@code boot}), or -1 for
     * none: a time of another boot, or one in the future, is no time at all.
     */
    long lastCommit(String boot, long now) {
        if (!boot.equals(store.get(TIMES_BOOT))) {
            return -1;
        }
        long last = parseTime(store.get(LAST_COMMIT), -1);
        return last > now ? -1 : last;
    }

    /** How many commits that change the shape the window holds in this boot, counting the ones reserved. */
    int activations(long now, String boot) {
        return recentActivations(now, boot).length;
    }

    /**
     * Counts {@code count} commits at {@code now} before they are made, in one write. A commit that did not happen
     * (the overlay manager refused it) is given back with {@link #cancelTrial} or {@link #giveBack}.
     */
    boolean reserve(long now, String boot, int count) {
        return store.commit(reservation(now, boot, count));
    }

    private Map<String, String> reservation(long now, String boot, int count) {
        long[] recent = recentActivations(now, boot);
        StringBuilder out = new StringBuilder();
        for (long time : recent) {
            out.append(time).append(',');
        }
        for (int i = 0; i < count; i++) {
            out.append(now).append(i + 1 < count ? "," : "");
        }
        Map<String, String> updates = new HashMap<>();
        updates.put(TIMES_BOOT, boot);
        updates.put(LAST_COMMIT, Long.toString(now));
        updates.put(ACTIVATIONS, out.toString());
        return updates;
    }

    /** Takes {@code count} commits that were reserved but not made out of the count. */
    boolean giveBack(int count) {
        return count <= 0 || store.commit(release(count));
    }

    private Map<String, String> release(int count) {
        String text = store.get(ACTIVATIONS);
        Map<String, String> updates = new HashMap<>();
        if (text == null || text.isEmpty()) {
            return updates;
        }
        String[] parts = text.split(",");
        StringBuilder out = new StringBuilder();
        for (int i = 0; i < parts.length - count; i++) {
            out.append(i == 0 ? "" : ",").append(parts[i]);
        }
        updates.put(ACTIVATIONS, parts.length - count <= 0 ? null : out.toString());
        return updates;
    }

    /** Notes the time of a commit that was made, for the spacing of the next one; it counts nothing. */
    boolean touchCommit(long now, String boot) {
        Map<String, String> updates = new HashMap<>();
        updates.put(TIMES_BOOT, boot);
        updates.put(LAST_COMMIT, Long.toString(now));
        return store.commit(updates);
    }

    private long[] recentActivations(long now, String boot) {
        String text = store.get(ACTIVATIONS);
        if (text == null || text.isEmpty() || !boot.equals(store.get(TIMES_BOOT))) {
            return new long[0];
        }
        String[] parts = text.split(",");
        long[] kept = new long[parts.length];
        int count = 0;
        for (String part : parts) {
            long time = parseTime(part, Long.MIN_VALUE);
            if (time != Long.MIN_VALUE && time <= now && now - time < CHURN_WINDOW_MILLIS) {
                kept[count++] = time;
            }
        }
        long[] out = new long[count];
        System.arraycopy(kept, 0, out, 0, count);
        return out;
    }

    private static long parseTime(String text, long otherwise) {
        if (text == null) {
            return otherwise;
        }
        try {
            return Long.parseLong(text);
        } catch (NumberFormatException e) {
            return otherwise;
        }
    }

    /** The request id the helper last answered finally, and the answer line, or null. */
    String answeredId() {
        return store.get(ANSWERED_ID);
    }

    String answeredLine() {
        return store.get(ANSWERED_LINE);
    }

    /** The boot the last final answer was given in: its line is only restored in that boot. */
    String answeredBoot() {
        return store.get(ANSWERED_BOOT);
    }

    boolean setAnswered(String id, String line, String boot) {
        Map<String, String> updates = new HashMap<>();
        updates.put(ANSWERED_ID, id);
        updates.put(ANSWERED_LINE, line);
        updates.put(ANSWERED_BOOT, boot);
        return store.commit(updates);
    }

    /**
     * What the helper keeps for one boot: the commit times, which are also tied to their boot and so need no
     * clearing to be right. The slots, the quarantine and the answered id stay: an id answered before the reboot is
     * not a new request when something notifies the key again.
     */
    boolean clearBoot() {
        Map<String, String> updates = new HashMap<>();
        updates.put(LAST_COMMIT, null);
        updates.put(ACTIVATIONS, null);
        updates.put(TIMES_BOOT, null);
        return store.commit(updates);
    }
}
