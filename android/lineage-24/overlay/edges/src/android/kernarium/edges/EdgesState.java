// SPDX-License-Identifier: Apache-2.0
package android.kernarium.edges;

import java.util.HashMap;
import java.util.Map;

/**
 * The helper's durable state, kept in device-protected storage: the slot that is in force and the body it was built
 * from, the previous slot, the trial of a shape that may not have finished, the quarantine of bodies that failed, and
 * what the helper keeps for one boot (the times of its commits and the answer it last gave).
 *
 * <p>The state is a key-value store whose {@link Store#commit} is all or nothing and says whether it reached
 * storage. A trial is written before the overlay is enabled, so that a crash leaves what reconciliation needs.
 */
final class EdgesState {
    /** All-or-nothing writes: a null value removes the key. Returns whether the write reached storage. */
    interface Store {
        String get(String key);

        boolean commit(Map<String, String> updates);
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
    private static final String LAST_COMMIT = "boot.lastCommit";
    private static final String ACTIVATIONS = "boot.activations";
    private static final String ANSWERED_ID = "boot.answeredId";
    private static final String ANSWERED_LINE = "boot.answeredLine";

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

    /** Writes the trial. The caller sends the enable only when this returned true. */
    boolean recordTrial(Trial trial) {
        Map<String, String> updates = new HashMap<>();
        updates.put(TRIAL_CANDIDATE, trial.candidate);
        updates.put(TRIAL_BODY, trial.body);
        updates.put(TRIAL_ID, trial.id);
        updates.put(TRIAL_PREVIOUS, trial.previous);
        updates.put(TRIAL_PREVIOUS_BODY, trial.previousBody);
        return store.commit(updates);
    }

    boolean clearTrial() {
        Map<String, String> updates = new HashMap<>();
        updates.put(TRIAL_CANDIDATE, null);
        updates.put(TRIAL_BODY, null);
        updates.put(TRIAL_ID, null);
        updates.put(TRIAL_PREVIOUS, null);
        updates.put(TRIAL_PREVIOUS_BODY, null);
        return store.commit(updates);
    }

    /** The candidate becomes the slot in force and the old one the previous slot, and the trial ends, in one write. */
    boolean promote(String slot, String body, String previous) {
        Map<String, String> updates = new HashMap<>();
        updates.put(GOOD_SLOT, slot);
        updates.put(GOOD_BODY, body);
        updates.put(PREVIOUS_SLOT, previous);
        updates.put(TRIAL_CANDIDATE, null);
        updates.put(TRIAL_BODY, null);
        updates.put(TRIAL_ID, null);
        updates.put(TRIAL_PREVIOUS, null);
        updates.put(TRIAL_PREVIOUS_BODY, null);
        return store.commit(updates);
    }

    /**
     * A trial that failed or did not finish ends: the body is quarantined, the slot in force is the one the trial
     * replaced (null for none, with its body), and the trial record goes, in one write, so that a crash cannot count
     * one failure twice. The first failure of a body refuses it for the rest of that boot; a second, under the same
     * build fingerprint, until the fingerprint changes.
     */
    boolean abandonTrial(String digest, String fingerprint, String boot, String goodSlot, String goodBody) {
        int failures = 1;
        String entry = store.get(QUARANTINE + digest);
        if (entry != null) {
            String[] parts = entry.split(",", 3);
            if (parts.length == 3 && parts[1].equals(fingerprint)) {
                failures = parseCount(parts[0]) + 1;
            }
        }
        Map<String, String> updates = new HashMap<>();
        updates.put(QUARANTINE + digest, failures + "," + fingerprint + "," + boot);
        updates.put(GOOD_SLOT, goodSlot);
        updates.put(GOOD_BODY, goodBody);
        updates.put(PREVIOUS_SLOT, null);
        updates.put(TRIAL_CANDIDATE, null);
        updates.put(TRIAL_BODY, null);
        updates.put(TRIAL_ID, null);
        updates.put(TRIAL_PREVIOUS, null);
        updates.put(TRIAL_PREVIOUS_BODY, null);
        return store.commit(updates);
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

    /** The time of the last commit that changed the enabled shape (elapsed milliseconds), or -1 for none this boot. */
    long lastCommit() {
        return parseTime(store.get(LAST_COMMIT), -1);
    }

    /** How many commits that changed the shape the window holds, dropping the older ones. */
    int activations(long now) {
        return recentActivations(now).length;
    }

    /** Notes a commit at {@code now}; when it changed the enabled shape it also counts as an activation. */
    boolean noteCommit(long now, boolean activation) {
        Map<String, String> updates = new HashMap<>();
        updates.put(LAST_COMMIT, Long.toString(now));
        if (activation) {
            long[] recent = recentActivations(now);
            StringBuilder out = new StringBuilder();
            for (long time : recent) {
                out.append(time).append(',');
            }
            updates.put(ACTIVATIONS, out.append(now).toString());
        }
        return store.commit(updates);
    }

    private long[] recentActivations(long now) {
        String text = store.get(ACTIVATIONS);
        if (text == null || text.isEmpty()) {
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

    boolean setAnswered(String id, String line) {
        Map<String, String> updates = new HashMap<>();
        updates.put(ANSWERED_ID, id);
        updates.put(ANSWERED_LINE, line);
        return store.commit(updates);
    }

    /** What the helper keeps for one boot: the commit times and the last answer. The slots and the quarantine stay. */
    boolean clearBoot() {
        Map<String, String> updates = new HashMap<>();
        updates.put(LAST_COMMIT, null);
        updates.put(ACTIVATIONS, null);
        updates.put(ANSWERED_ID, null);
        updates.put(ANSWERED_LINE, null);
        return store.commit(updates);
    }
}
