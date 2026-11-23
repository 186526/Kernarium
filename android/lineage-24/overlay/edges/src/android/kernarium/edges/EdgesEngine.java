// SPDX-License-Identifier: Apache-2.0
package android.kernarium.edges;

/**
 * The helper's logic: one request in, one answer out, with the overlay slots, the trial and the budget between them.
 * It runs only in the system user's process, and it reaches the platform only through {@link EdgesPorts}.
 *
 * <p>A request goes through, in this order: the answered-id test (a request already answered writes nothing), the
 * grammar, the quarantine, the ranges of the display, then a check (which only verifies), a duplicate (which only
 * verifies) or a new shape. A new shape waits for the commit budget, goes into the slot that is not in force, is
 * recorded as a trial before it is enabled, is verified against the display and either becomes the slot in force or
 * is rolled back and its body quarantined. A crash at any step leaves a trial record, which {@link #reconcile}
 * restores from at the next process start.
 */
final class EdgesEngine {
    /** The two slots, the only overlay names the helper uses. */
    static final String SLOT_A = "edges_a";
    static final String SLOT_B = "edges_b";
    /** At most one commit in this time; a request that needs one waits, and a newer request replaces it. */
    static final long COMMIT_SPACING_MILLIS = 5000;
    /** The longest a commit's verification waits for the display. */
    static final long VERIFY_MILLIS = 5000;
    /** The longest a check waits for the display to show what it checks. */
    static final long CHECK_MILLIS = 2000;
    /** At most this many shape changes in the window of {@link EdgesState#CHURN_WINDOW_MILLIS}. */
    static final int CHURN_LIMIT = 12;
    /** How many requests one run takes one after another. */
    static final int MAXIMUM_ROUNDS = 8;
    /** The state a request answers when a newer request took its place. */
    private static final String SUPERSEDED = "superseded";

    private final EdgesPorts ports;
    private final EdgesState state;
    private boolean reconciled;

    EdgesEngine(EdgesPorts ports, EdgesState state) {
        this.ports = ports;
        this.state = state;
    }

    /** Whether this process may arm the job and act: only the system user's does. */
    boolean shouldAct() {
        return ports.userId() == 0;
    }

    private static String other(String slot) {
        return SLOT_A.equals(slot) ? SLOT_B : SLOT_A;
    }

    /** The first boot broadcast: forgets what lasts one boot, restores from a trial that did not finish, answers. */
    synchronized void onBoot() {
        if (!shouldAct()) {
            return;
        }
        state.clearBoot();
        reconcile();
        answerBoot();
    }

    /** The later boot broadcast: answers when no request has been answered since. */
    synchronized void onBootCompleted() {
        if (!shouldAct()) {
            return;
        }
        if (!reconciled) {
            reconcile();
        }
        answerBoot();
    }

    private void answerBoot() {
        String current = ports.readAnswer();
        if (current != null && !current.isEmpty() && !current.startsWith("v=1 n=boot ")) {
            return;
        }
        EdgesPorts.Slots slots = ports.slots();
        String good = state.goodSlot();
        String line;
        if (good != null && slots.enabled(good)) {
            String digest = state.goodDigest();
            line = digest == null ? EdgesRequest.answer("boot", -1, null, "lost")
                    : EdgesRequest.answer("boot", -1, digest, "applied");
        } else {
            line = EdgesRequest.answer("boot", -1, "off", "off");
        }
        if (!line.equals(current)) {
            ports.writeAnswer(line);
        }
    }

    /**
     * Brings the state and the overlay manager back in step. A trial that exists did not finish: the slot that was in
     * force is restored from the overlay manager's own state, or off, the body is quarantined and the record goes.
     * Then the recorded slot in force is compared with what is enabled, so that an updated image with kept data and a
     * reset instance need no case of their own.
     */
    synchronized void reconcile() {
        if (!shouldAct()) {
            return;
        }
        reconciled = true;
        EdgesState.Trial trial = state.trial();
        if (trial != null) {
            EdgesPorts.Slots slots = ports.slots();
            String enable = trial.previous != null && slots.exists(trial.previous) && !slots.enabled(trial.previous)
                    ? trial.previous : null;
            String disable = slots.enabled(trial.candidate) ? trial.candidate : null;
            boolean restored = true;
            if (enable != null || disable != null) {
                try {
                    ports.commit(enable, disable);
                    state.noteCommit(ports.elapsedRealtime(), true);
                } catch (EdgesPorts.EdgesException e) {
                    restored = false;
                }
            }
            if (restored) {
                state.abandonTrial(trial.body == null ? "-" : EdgesRequest.digest(trial.body), ports.fingerprint(),
                        ports.bootToken(), trial.previous, trial.previousBody);
            }
        }
        sync();
    }

    /** The slot in force follows what is enabled: a slot that was enabled or disabled behind the helper's back. */
    private void sync() {
        EdgesPorts.Slots slots = ports.slots();
        String good = state.goodSlot();
        if (slots.enabled(SLOT_A) && slots.enabled(SLOT_B)) {
            String drop = SLOT_B.equals(good) ? SLOT_A : SLOT_B;
            try {
                ports.commit(null, drop);
                state.noteCommit(ports.elapsedRealtime(), true);
            } catch (EdgesPorts.EdgesException e) {
                return;
            }
            slots = ports.slots();
        }
        String enabled = slots.enabled(SLOT_A) ? SLOT_A : slots.enabled(SLOT_B) ? SLOT_B : null;
        if (enabled == null) {
            if (good != null) {
                state.setGood(null, null, slots.exists(good) ? good : null);
            }
        } else if (!enabled.equals(good)) {
            state.setGood(enabled, null, null);
        }
    }

    /**
     * The job's body: takes the key's request, then any newer one, until the key holds a request that was already
     * answered. Each round that finds a request answered finally writes nothing, or restores a lost final answer.
     */
    synchronized void run() {
        if (!shouldAct()) {
            return;
        }
        if (!reconciled) {
            reconcile();
        }
        try {
            for (int round = 0; round < MAXIMUM_ROUNDS; round++) {
                String line = ports.readRequest();
                if (line == null || line.isEmpty()) {
                    return;
                }
                if (!handle(EdgesRequest.parse(line))) {
                    return;
                }
            }
        } catch (RuntimeException e) {
            // Whatever stopped a trial, put the slot that was in force back before the process goes on.
            reconcile();
            throw e;
        }
    }

    /** Handles a parsed line; returns true when the key should be read again for a newer one. */
    private boolean handle(EdgesRequest.Parsed parsed) {
        if (parsed.error != null) {
            writeIfChanged(EdgesRequest.answer(parsed.id, parsed.generation, null, parsed.error));
            return false;
        }
        // The answered-id test comes before anything is written: a notification that changed nothing costs nothing.
        if (parsed.id.equals(state.answeredId())) {
            String line = state.answeredLine();
            if (line != null) {
                writeIfChanged(line);
            }
            return false;
        }
        final String digest = parsed.digest();
        ports.writeAnswer(EdgesRequest.answer(parsed.id, parsed.generation, digest, "pending"));
        String result = decide(parsed, digest);
        if (SUPERSEDED.equals(result)) {
            return true;
        }
        String line = EdgesRequest.answer(parsed.id, parsed.generation, digest, result);
        ports.writeAnswer(line);
        state.setAnswered(parsed.id, line);
        return true;
    }

    private void writeIfChanged(String line) {
        if (!line.equals(ports.readAnswer())) {
            ports.writeAnswer(line);
        }
    }

    private String decide(EdgesRequest.Parsed parsed, String digest) {
        EdgesRequest.Body body = parsed.body;
        if (body != null && state.quarantined(digest, ports.fingerprint(), ports.bootToken())) {
            return "refused:quarantined";
        }
        EdgesShape.Display display = ports.display();
        EdgesShape.Shape shape = null;
        if (body != null) {
            if (!EdgesShape.legal(body, display)) {
                return "refused:range";
            }
            shape = EdgesShape.build(body, display);
            if (shape == null) {
                return "refused:range";
            }
        }
        if (parsed.mode == 'c') {
            return check(digest, shape);
        }
        return apply(parsed, digest, shape);
    }

    /** A check only verifies. It never reaches a commit, and a repair is a separate, later apply. */
    private String check(String digest, EdgesShape.Shape shape) {
        EdgesPorts.Slots slots = ports.slots();
        if (shape == null) {
            return !slots.enabled(SLOT_A) && !slots.enabled(SLOT_B) ? "off" : "lost";
        }
        return holds(slots, digest, shape) ? "applied" : "lost";
    }

    /** Whether the shape is in force: the good slot enabled, the other not, the display showing it. */
    private boolean holds(EdgesPorts.Slots slots, String digest, EdgesShape.Shape shape) {
        String good = state.goodSlot();
        String goodDigest = state.goodDigest();
        if (good == null || goodDigest == null || !goodDigest.equals(digest)) {
            return false;
        }
        if (!slots.enabled(good) || slots.enabled(other(good))) {
            return false;
        }
        return ports.check(shape, CHECK_MILLIS) == null;
    }

    private String apply(EdgesRequest.Parsed parsed, String digest, EdgesShape.Shape shape) {
        EdgesPorts.Slots slots = ports.slots();
        if (shape == null) {
            return off(parsed, slots);
        }
        // A duplicate of what is in force only verifies; when the state does not hold the apply commits as new.
        if (holds(slots, digest, shape)) {
            return "applied";
        }
        return install(parsed, digest, shape);
    }

    /** The budget: the churn limit, then the spacing of commits; null when a commit may go now. */
    private String gate(EdgesRequest.Parsed parsed) {
        if (state.activations(ports.elapsedRealtime()) >= CHURN_LIMIT) {
            return "refused:busy";
        }
        long last = state.lastCommit();
        while (last >= 0) {
            long wait = last + COMMIT_SPACING_MILLIS - ports.elapsedRealtime();
            if (wait <= 0) {
                break;
            }
            ports.sleep(Math.min(wait, 500));
            if (!stillTheRequest(parsed.id)) {
                return SUPERSEDED;
            }
        }
        return null;
    }

    private boolean stillTheRequest(String id) {
        String line = ports.readRequest();
        if (line == null) {
            return false;
        }
        EdgesRequest.Parsed now = EdgesRequest.parse(line);
        return now.error == null && id.equals(now.id);
    }

    private String off(EdgesRequest.Parsed parsed, EdgesPorts.Slots first) {
        if (!first.enabled(SLOT_A) && !first.enabled(SLOT_B)) {
            sync();
            return "off";
        }
        String gated = gate(parsed);
        if (gated != null) {
            return gated;
        }
        EdgesPorts.Slots slots = ports.slots();
        String previous = null;
        try {
            for (String slot : new String[] {SLOT_A, SLOT_B}) {
                if (slots.enabled(slot)) {
                    ports.commit(null, slot);
                    state.noteCommit(ports.elapsedRealtime(), true);
                    previous = slot;
                }
            }
        } catch (EdgesPorts.EdgesException e) {
            state.noteCommit(ports.elapsedRealtime(), false);
            return "error:commit";
        }
        EdgesPorts.Slots after = ports.slots();
        if (after.enabled(SLOT_A) || after.enabled(SLOT_B)) {
            return "error:commit";
        }
        state.setGood(null, null, previous);
        return "off";
    }

    /** Puts a new shape in force: slots, trial, commit, verification, then promotion or rollback. */
    private String install(EdgesRequest.Parsed parsed, String digest, EdgesShape.Shape shape) {
        String gated = gate(parsed);
        if (gated != null) {
            return gated;
        }
        // The slots are read again: the wait for the budget can be long.
        EdgesPorts.Slots slots = ports.slots();
        String recorded = state.goodSlot();
        String good = recorded != null && slots.enabled(recorded) ? recorded
                : slots.enabled(SLOT_A) ? SLOT_A : slots.enabled(SLOT_B) ? SLOT_B : null;
        String goodBody = good != null && good.equals(recorded) ? state.goodBody() : null;
        String candidate = good == null ? SLOT_A : other(good);
        String canonical = parsed.canonical();
        try {
            if (slots.exists(candidate)) {
                ports.unregister(candidate);
            }
            ports.register(candidate, shape);
        } catch (EdgesPorts.EdgesException e) {
            return "error:commit";
        }
        EdgesState.Trial trial = new EdgesState.Trial(candidate, canonical, parsed.id, good, goodBody);
        if (!state.recordTrial(trial)) {
            return "error:commit";
        }
        // The listener is registered before the commit, so that no display change after it is missed.
        EdgesPorts.Verification verification = ports.beginVerification();
        String mismatch;
        try {
            try {
                ports.commit(candidate, good);
            } catch (EdgesPorts.EdgesException e) {
                state.noteCommit(ports.elapsedRealtime(), false);
                state.clearTrial();
                return "error:commit";
            }
            state.noteCommit(ports.elapsedRealtime(), true);
            mismatch = verification.await(shape, VERIFY_MILLIS);
        } finally {
            verification.close();
        }
        if (mismatch == null && state.promote(candidate, canonical, good)) {
            return "applied";
        }
        rollback(trial, digest);
        return mismatch == null ? "error:commit" : "error:verify";
    }

    /** One transaction restores the slot that was in force (enable it, disable the candidate) or off. */
    private void rollback(EdgesState.Trial trial, String digest) {
        EdgesPorts.Slots slots = ports.slots();
        String enable = trial.previous != null && slots.exists(trial.previous) && !slots.enabled(trial.previous)
                ? trial.previous : null;
        String disable = slots.enabled(trial.candidate) ? trial.candidate : null;
        try {
            if (enable != null || disable != null) {
                ports.commit(enable, disable);
                state.noteCommit(ports.elapsedRealtime(), true);
            }
        } catch (EdgesPorts.EdgesException e) {
            // The trial record stays, and the next process start restores from it.
            return;
        }
        state.abandonTrial(digest, ports.fingerprint(), ports.bootToken(), trial.previous, trial.previousBody);
    }
}
