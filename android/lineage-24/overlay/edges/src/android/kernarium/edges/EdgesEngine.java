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
 * restores from at the next process start, and a trial that is still recorded when the next request comes is
 * restored before that request is taken.
 *
 * <p>Every commit that changes what is enabled is counted in the durable state before it is made. A trial counts two,
 * the enable and the rollback that a failed verification or a crash needs, so that the rollback is always within the
 * limit; a trial that is promoted gives the rollback back.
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
        onBoot(true);
    }

    /** As {@link #onBoot()}; with {@code armed} false the helper is not watching the key yet, so it advertises nothing. */
    synchronized void onBoot(boolean armed) {
        if (!shouldAct()) {
            return;
        }
        state.clearBoot();
        reconcile();
        if (armed) {
            answerBoot();
        }
    }

    /** The later boot broadcast: answers when no request has been answered since. */
    synchronized void onBootCompleted() {
        onBootCompleted(true);
    }

    synchronized void onBootCompleted(boolean armed) {
        if (!shouldAct()) {
            return;
        }
        if (!reconciled) {
            reconcile();
        }
        if (armed) {
            answerBoot();
        }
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
            line = digest == null || slots.enabled(other(good)) ? EdgesRequest.answer("boot", -1, null, "lost")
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
     * Then the recorded slot in force follows what is enabled, so that an updated image with kept data and a reset
     * instance need no case of their own. Only a recorded trial is ever repaired in the overlay manager: what a shell
     * changed is left for a check to report and for the next apply to put right.
     */
    synchronized void reconcile() {
        if (!shouldAct()) {
            return;
        }
        reconciled = true;
        recoverTrial();
        sync();
    }

    /** Restores from the recorded trial, if any, with the commit that was counted for it; true when none is left. */
    private boolean recoverTrial() {
        EdgesState.Trial trial = state.trial();
        if (trial == null) {
            return true;
        }
        return rollback(trial, trial.body == null ? "-" : EdgesRequest.digest(trial.body), true);
    }

    /** The slot in force follows what is enabled. It only reads the overlay manager. */
    private void sync() {
        EdgesPorts.Slots slots = ports.slots();
        String good = state.goodSlot();
        if (good != null && slots.enabled(good)) {
            return;
        }
        String enabled = slots.enabled(SLOT_A) ? SLOT_A : slots.enabled(SLOT_B) ? SLOT_B : null;
        if (enabled == null) {
            if (good != null) {
                state.setGood(null, null, slots.exists(good) ? good : null);
            }
        } else {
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
        final String boot = ports.bootToken();
        // The answered-id test comes before anything is written: a notification that changed nothing costs nothing.
        // The id outlives a reboot, so that nothing takes the previous boot's request as a new one; its answer line
        // is only put back in the boot it was given in.
        if (parsed.id.equals(state.answeredId())) {
            String line = state.answeredLine();
            if (line != null && boot.equals(state.answeredBoot())) {
                writeIfChanged(line);
            }
            return false;
        }
        // The answer of an off request names `off`, not the digest of its body.
        final String digest = parsed.isOff() ? "off" : parsed.digest();
        ports.writeAnswer(EdgesRequest.answer(parsed.id, parsed.generation, digest, "pending"));
        String result = decide(parsed, digest);
        if (SUPERSEDED.equals(result)) {
            return true;
        }
        String line = EdgesRequest.answer(parsed.id, parsed.generation, digest, result);
        // The record comes before the property: a process that ends between the two leaves a record whose answer the
        // next notification puts back, and never a final answer that the next notification asks again. A record that
        // cannot be written is a failure to say so: an answer the host takes as not applied, and the request stays
        // open, so that nothing a restart does contradicts what the host was told.
        if (!state.setAnswered(parsed.id, line, boot)) {
            line = EdgesRequest.answer(parsed.id, parsed.generation, digest, "error:commit");
        }
        ports.writeAnswer(line);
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
        EdgesVerifier.Target target = null;
        if (body != null) {
            EdgesShape.Display display = ports.display();
            if (!EdgesShape.legal(body, display)) {
                return "refused:range";
            }
            EdgesShape.Shape shape = EdgesShape.build(body, display);
            if (shape == null) {
                return "refused:range";
            }
            target = new EdgesVerifier.Target(body, shape, display);
        }
        // What an earlier trial left outstanding is put right before anything is judged or changed on top of it; an
        // off request needs no restoring, because it supersedes the trial.
        if ((parsed.mode == 'c' || target != null) && !recoverTrial()) {
            return "error:commit";
        }
        // The recovery can have quarantined this very body (the trial it ended was this body's): it is refused now, not
        // tried again and promoted.
        if (body != null && state.quarantined(digest, ports.fingerprint(), ports.bootToken())) {
            return "refused:quarantined";
        }
        if (parsed.mode == 'c') {
            return check(digest, target);
        }
        return apply(parsed, digest, target);
    }

    /** A check only verifies. It never reaches a commit, and a repair is a separate, later apply. */
    private String check(String digest, EdgesVerifier.Target target) {
        EdgesPorts.Slots slots = ports.slots();
        if (target == null) {
            return !slots.enabled(SLOT_A) && !slots.enabled(SLOT_B) ? "off" : "lost";
        }
        EdgesVerifier.Result held = holds(slots, digest, target);
        return held.shown() ? "applied" : held.outOfRange() ? "refused:range" : "lost";
    }

    /** Whether the shape is in force: the good slot enabled, the other not, the display showing it. */
    private EdgesVerifier.Result holds(EdgesPorts.Slots slots, String digest, EdgesVerifier.Target target) {
        String good = state.goodSlot();
        String goodDigest = state.goodDigest();
        if (good == null || goodDigest == null || !goodDigest.equals(digest)) {
            return EdgesVerifier.Result.differs("another shape is in force");
        }
        if (!slots.enabled(good) || slots.enabled(other(good))) {
            return EdgesVerifier.Result.differs("the slots are not as recorded");
        }
        return ports.check(target, CHECK_MILLIS);
    }

    private String apply(EdgesRequest.Parsed parsed, String digest, EdgesVerifier.Target target) {
        EdgesPorts.Slots slots = ports.slots();
        if (target == null) {
            return off(parsed, slots);
        }
        // A duplicate of what is in force only verifies; when the state does not hold the apply commits as new.
        EdgesVerifier.Result held = holds(slots, digest, target);
        if (held.shown()) {
            return "applied";
        }
        if (held.outOfRange()) {
            return "refused:range";
        }
        return install(parsed, digest, target);
    }

    /**
     * The budget: the churn limit, which holds {@code needed} more commits than it counts, then the spacing of
     * commits; null when the commits may go now.
     */
    private String gate(EdgesRequest.Parsed parsed, int needed) {
        final String boot = ports.bootToken();
        if (state.activations(ports.elapsedRealtime(), boot) + needed > CHURN_LIMIT) {
            return "refused:busy";
        }
        while (true) {
            long now = ports.elapsedRealtime();
            long last = state.lastCommit(boot, now);
            long wait = last < 0 ? 0 : last + COMMIT_SPACING_MILLIS - now;
            if (wait <= 0) {
                return null;
            }
            ports.sleep(Math.min(wait, 500));
            if (!stillTheRequest(parsed.id)) {
                return SUPERSEDED;
            }
        }
    }

    private boolean stillTheRequest(String id) {
        String line = ports.readRequest();
        if (line == null) {
            return false;
        }
        EdgesRequest.Parsed now = EdgesRequest.parse(line);
        return now.error == null && id.equals(now.id);
    }

    /**
     * Off disables every enabled slot and ends whatever trial is outstanding: nothing may enable a shape after it. A trial
     * that is still recorded holds the commit its rollback owes, and the disable of its candidate is that commit, so an
     * unverified shape is never left enabled because the window says busy.
     */
    private String off(EdgesRequest.Parsed parsed, EdgesPorts.Slots first) {
        if (!first.enabled(SLOT_A) && !first.enabled(SLOT_B)) {
            return settleOff(first.exists(SLOT_A) ? SLOT_A : first.exists(SLOT_B) ? SLOT_B : null) ? "off" : "error:commit";
        }
        String gated = gate(parsed, reservationFor(first));
        if (gated != null) {
            return gated;
        }
        EdgesPorts.Slots slots = ports.slots();
        final int owed = ownedCommit(slots);
        final int needed = (slots.enabled(SLOT_A) ? 1 : 0) + (slots.enabled(SLOT_B) ? 1 : 0);
        final int reserved = Math.max(0, needed - owed);
        final String boot = ports.bootToken();
        if (reserved > 0 && !state.reserve(ports.elapsedRealtime(), boot, reserved)) {
            return "error:commit";
        }
        String previous = null;
        int made = 0;
        try {
            for (String slot : new String[] {SLOT_A, SLOT_B}) {
                if (slots.enabled(slot)) {
                    ports.commit(null, slot);
                    made++;
                    state.touchCommit(ports.elapsedRealtime(), boot);
                    previous = slot;
                }
            }
        } catch (EdgesPorts.EdgesException e) {
            state.giveBack(reserved - Math.max(0, made - owed));
            return "error:commit";
        }
        EdgesPorts.Slots after = ports.slots();
        if (after.enabled(SLOT_A) || after.enabled(SLOT_B)) {
            return "error:commit";
        }
        return settleOff(previous) ? "off" : "error:commit";
    }

    /** The commits an off has to reserve: the enabled slots, less the one the outstanding trial already holds. */
    private int reservationFor(EdgesPorts.Slots slots) {
        return (slots.enabled(SLOT_A) ? 1 : 0) + (slots.enabled(SLOT_B) ? 1 : 0) - ownedCommit(slots);
    }

    /** 1 when a recorded trial's candidate is enabled: its rollback commit is reserved, and an off may use it. */
    private int ownedCommit(EdgesPorts.Slots slots) {
        EdgesState.Trial trial = state.trial();
        return trial != null && slots.enabled(trial.candidate) ? 1 : 0;
    }

    /**
     * Nothing is in force any more: a trial that is still recorded is superseded, and its body quarantined. False when
     * the record of it could not be written, so that the host is not told off while a restart would bring a shape back.
     */
    private boolean settleOff(String previous) {
        EdgesState.Trial trial = state.trial();
        String quarantined = trial == null || trial.body == null ? null : EdgesRequest.digest(trial.body);
        return state.finishOff(previous, quarantined, ports.fingerprint(), ports.bootToken());
    }

    /** Puts a new shape in force: slots, trial, commit, verification, then promotion or rollback. */
    private String install(EdgesRequest.Parsed parsed, String digest, EdgesVerifier.Target target) {
        String gated = gate(parsed, EdgesState.TRIAL_COMMITS);
        if (gated != null) {
            return gated;
        }
        // The display can change its mode while the commit waits for its budget: the shape is for the mode it has now.
        EdgesShape.Shape shape = target.shapeFor(ports.display());
        if (shape == null) {
            return "refused:range";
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
        final String boot = ports.bootToken();
        EdgesState.Trial trial = new EdgesState.Trial(candidate, canonical, parsed.id, good, goodBody);
        if (!state.beginTrial(trial, ports.elapsedRealtime(), boot)) {
            return "error:commit";
        }
        // The listener is registered before the commit, so that no display change after it is missed.
        EdgesPorts.Verification verification = ports.beginVerification();
        EdgesVerifier.Result result;
        try {
            try {
                ports.commit(candidate, good);
            } catch (EdgesPorts.EdgesException e) {
                state.cancelTrial();
                return "error:commit";
            }
            state.touchCommit(ports.elapsedRealtime(), boot);
            result = verification.await(target, VERIFY_MILLIS);
        } finally {
            verification.close();
        }
        if (result.shown() && state.promote(candidate, canonical, good)) {
            return "applied";
        }
        // A body that fails on the display is quarantined; one that does not fit the mode the display changed to is not.
        rollback(trial, digest, !result.outOfRange());
        return result.shown() ? "error:commit" : result.outOfRange() ? "refused:range" : "error:verify";
    }

    /**
     * One transaction restores the slot that was in force (enable it, disable the candidate) or off, with the commit
     * that the trial counted for it. When the overlay manager refuses it the trial stays, and the next request or
     * process start restores from it. Returns whether the trial is gone.
     */
    private boolean rollback(EdgesState.Trial trial, String digest, boolean quarantine) {
        EdgesPorts.Slots slots = ports.slots();
        String enable = trial.previous != null && slots.exists(trial.previous) && !slots.enabled(trial.previous)
                ? trial.previous : null;
        String disable = slots.enabled(trial.candidate) ? trial.candidate : null;
        try {
            if (enable != null || disable != null) {
                ports.commit(enable, disable);
                state.touchCommit(ports.elapsedRealtime(), ports.bootToken());
            }
        } catch (EdgesPorts.EdgesException e) {
            return false;
        }
        return state.abandonTrial(digest, ports.fingerprint(), ports.bootToken(), trial.previous, trial.previousBody,
                quarantine);
    }
}
