// SPDX-License-Identifier: GPL-2.0-or-later
package android.kernarium.edges;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * The helper's logic against a fake overlay manager, a fake display and a fake clock: the answered-id test, checks
 * that only verify, the slot plan and its reconciliation after a crash at each step, the quarantine, the commit
 * budget and the churn limit, the user scope and the boot answers. The names of the review checklist's items
 * (design section 6) are in the headings.
 */
public final class EdgesEngineTest {
    private static int checks;
    /** The runs killed at a step, which the matrix below must reach for it to mean anything. */
    private static int crashed;

    private static void check(boolean condition, String what) {
        checks++;
        if (!condition) {
            throw new AssertionError(what);
        }
    }

    private static void same(Object expected, Object actual, String what) {
        check(expected == null ? actual == null : expected.equals(actual), what + ": expected <" + expected + "> but was <" + actual + ">");
    }

    private static final String ISLAND = "top=0,28,189,73 bottom=322,68 rt=124 rb=124 pad=37";
    private static final String ISLAND_RIGHT = "top=3,28,189,73 bottom=322,68 rt=124 rb=124 pad=37";
    private static final String CORNERS = "top=- bottom=- rt=64 rb=64 pad=19";

    /** A device: the fake platform, the durable store, and an engine over both that a "restart" replaces. */
    private static final class Rig {
        final FakePorts ports = new FakePorts();
        final MemoryStore store = new MemoryStore();
        EdgesEngine engine = new EdgesEngine(ports, new EdgesState(store));
        int ids;

        /** A killed and restarted process: a new engine over the same platform and storage. */
        void restart() {
            engine = new EdgesEngine(ports, new EdgesState(store));
        }

        String send(String mode, String body) {
            String id = String.format("%08x", ++ids);
            ports.request = "v=1 n=" + id + " g=" + ids + " m=" + mode + " " + body;
            engine.run();
            check(ports.verificationsBegun == ports.verificationsClosed, "every verification begun is closed");
            return id;
        }

        /** The final state of the last request, from the last answer written. */
        String state() {
            String last = ports.answer;
            return last.substring(last.lastIndexOf("s=") + 2);
        }

        String apply(String body) {
            send("a", body);
            return state();
        }

        EdgesState state2() {
            return new EdgesState(store);
        }
    }

    private static int writesPending(Rig rig) {
        int n = 0;
        for (String answer : rig.ports.answers) {
            if (answer.endsWith("s=pending")) {
                n++;
            }
        }
        return n;
    }

    // ---- checklist 2: the answered id comes first
    private static void answeredId() {
        Rig rig = new Rig();
        String id = rig.send("a", ISLAND);
        same("applied", rig.state(), "the first apply");
        same(Arrays.asList("v=1 n=" + id + " g=1 d=" + EdgesRequest.digest(canonical(ISLAND)) + " s=pending",
                "v=1 n=" + id + " g=1 d=" + EdgesRequest.digest(canonical(ISLAND)) + " s=applied"), rig.ports.answers, "pending, then the final answer");
        int commits = rig.ports.count("commit");
        int writes = rig.ports.answers.size();
        for (int i = 0; i < 100; i++) {
            rig.engine.run();
        }
        same(commits, rig.ports.count("commit"), "100 bare notifications commit nothing");
        same(writes, rig.ports.answers.size(), "100 bare notifications write nothing (and never `pending`)");
        // The property lost the final answer: the run restores it, and writes no `pending`.
        String final_ = rig.ports.answer;
        rig.ports.answer = "";
        rig.engine.run();
        same(final_, rig.ports.answer, "a lost final answer is restored");
        same(1, writesPending(rig) , "still one `pending`");
        // Another process (a restart) answers the same: the id is durable for the boot.
        rig.ports.answer = "";
        rig.restart();
        rig.engine.run();
        same(final_, rig.ports.answer, "restored after a restart");
        same(1, writesPending(rig), "no `pending` after a restart either");
        // The persisted request is not asked again after a boot, because the boot clears what lasts one boot, and a
        // boot never commits one: the commit count stays.
        rig.ports.boot = "boot-2";
        rig.engine.onBoot();
        same(commits, rig.ports.count("commit"), "a boot never commits a request");
        // A syntax refusal is written once, not at every notification.
        rig.ports.request = "garbage";
        rig.engine.run();
        int n = rig.ports.answers.size();
        rig.engine.run();
        same(n, rig.ports.answers.size(), "a refusal that stands is not written again");
        same("v=1 n=- g=- d=- s=refused:syntax", rig.ports.answer, "the refusal of a line with no id");
    }

    private static String canonical(String body) {
        return EdgesRequest.parse("v=1 n=00000000 g=1 m=a " + body).canonical();
    }

    // ---- checklist 3: checks verify only
    private static void checks() {
        Rig rig = new Rig();
        rig.apply(ISLAND);
        int before = rig.ports.log.size();
        String id = rig.send("c", ISLAND);
        same("applied", rig.state(), "a check of what is in force");
        same("v=1 n=" + id + " g=" + rig.ids + " d=" + EdgesRequest.digest(canonical(ISLAND)) + " s=applied", rig.ports.answer, "the check's own answer");
        check(noTransaction(rig, before), "a check commits nothing");
        // A shell disabled the good slot behind the helper's back: a check answers lost, for its own id, and changes nothing.
        rig.ports.slots.get(EdgesEngine.SLOT_A).enabled = false;
        before = rig.ports.log.size();
        id = rig.send("c", ISLAND);
        same("v=1 n=" + id + " g=" + rig.ids + " d=" + EdgesRequest.digest(canonical(ISLAND)) + " s=lost", rig.ports.answer, "lost for the check's own id and generation");
        check(noTransaction(rig, before), "a check that finds the state lost repairs nothing");
        check(!rig.ports.slots.get(EdgesEngine.SLOT_A).enabled, "the slot is still disabled");
        // A check of another body than the one in force is lost too, and a check on a mismatching display.
        rig.ports.slots.get(EdgesEngine.SLOT_A).enabled = true;
        before = rig.ports.log.size();
        rig.send("c", ISLAND_RIGHT);
        same("lost", rig.state(), "a check of another body");
        rig.ports.perturb = observed -> observed.padding += 9;
        rig.send("c", ISLAND);
        same("lost", rig.state(), "a check on a display that no longer shows the shape");
        rig.ports.perturb = null;
        check(noTransaction(rig, before), "no check commits, registers or unregisters");
        // A check of off.
        rig.send("c", "off");
        same("lost", rig.state(), "a check of off while a slot is enabled");
        // The next apply repairs it.
        rig.ports.slots.get(EdgesEngine.SLOT_A).enabled = false;
        before = rig.ports.log.size();
        rig.send("a", ISLAND);
        same("applied", rig.state(), "the apply that repairs");
        check(!noTransaction(rig, before), "the repairing apply commits as new");
        // A duplicate apply that holds commits nothing; one whose state does not hold commits as new.
        before = rig.ports.log.size();
        rig.send("a", ISLAND);
        same("applied", rig.state(), "a duplicate apply");
        check(noTransaction(rig, before), "a duplicate that holds commits nothing");
        // The ranges are those of the current mode, for a check too.
        rig.ports.display = new EdgesShape.Display(1668, 2420, 320);
        rig.send("c", ISLAND);
        same("refused:range", rig.state(), "a check after the display became a large screen (checklist 9)");
        rig.ports.display = new EdgesShape.Display(804, 1748, 320);
        // A check of off with nothing enabled.
        Rig empty = new Rig();
        empty.send("c", "off");
        same("off", empty.state(), "a check of off while nothing is enabled");
        // Checks and duplicates never count against the churn limit.
        for (int i = 0; i < 40; i++) {
            rig.send("c", ISLAND);
            rig.send("a", ISLAND);
        }
        rig.ports.clock += 6000;
        rig.send("a", ISLAND_RIGHT);
        same("applied", rig.state(), "a new shape after 80 checks and duplicates");
    }

    private static boolean noTransaction(Rig rig, int from) {
        for (String entry : rig.ports.log.subList(from, rig.ports.log.size())) {
            if (entry.startsWith("commit") || entry.startsWith("register") || entry.startsWith("unregister")) {
                return false;
            }
        }
        return true;
    }

    // ---- checklist 4: verification
    private static void verification() {
        Rig rig = new Rig();
        rig.apply(ISLAND);
        int begin = rig.ports.log.indexOf("begin-verification");
        int commit = -1;
        for (int i = 0; i < rig.ports.log.size(); i++) {
            if (rig.ports.log.get(i).startsWith("commit +")) {
                commit = i;
            }
        }
        check(begin >= 0 && begin < commit, "the listener is registered before the commit");
        // For the display's actual rotation.
        Rig turned = new Rig();
        turned.ports.rotation = 1;
        same("applied", turned.apply(ISLAND), "a display turned a quarter turn shows the turned shape");
        turned.ports.rotation = 3;
        same("applied", turned.apply(ISLAND_RIGHT), "and the other way");
        // A shape shifted sideways at the same size fails and is rolled back.
        Rig bad = new Rig();
        same("applied", bad.apply(ISLAND), "a first shape");
        bad.ports.perturb = observed -> {
            int[] top = observed.bounds[1];
            if (top != null) {
                observed.bounds[1] = new int[] {top[0] + 1, top[1], top[2] + 1, top[3]};
            }
        };
        same("error:verify", bad.apply(ISLAND_RIGHT), "a shifted capsule does not verify");
        bad.ports.perturb = null;
        same("edges_a", bad.state2().goodSlot(), "the slot that was in force is back");
        check(bad.ports.slots.get("edges_a").enabled && !bad.ports.slots.get("edges_b").enabled, "rolled back in the overlay manager");
        same(null, bad.state2().trial(), "no trial is left");
        same(canonical(ISLAND), bad.state2().goodBody(), "the body in force is the earlier one");
        same("refused:quarantined", bad.apply(ISLAND_RIGHT), "the failed body is refused for the rest of the boot");
        // A failed first shape rolls back to off.
        Rig first = new Rig();
        first.ports.forcedMismatch = "no";
        same("error:verify", first.apply(ISLAND), "a first shape that does not verify");
        check(first.ports.enabledSlot() == null, "rolled back to off");
        same(null, first.state2().goodSlot(), "no slot in force");
        // One transaction restores: enable the previous, disable the candidate.
        check(bad.ports.log.contains("commit +edges_a -edges_b"), "one transaction restores the previous slot");
    }

    // ---- checklist 5: budget and churn
    private static void budgetAndChurn() {
        Rig rig = new Rig();
        long start = rig.ports.clock;
        String[] bodies = {ISLAND, ISLAND_RIGHT};
        for (int i = 0; i < 12; i++) {
            same("applied", rig.apply(bodies[i % 2]), "change " + (i + 1));
            rig.ports.clock += 6000;
        }
        for (int i = 1; i < rig.ports.commitTimes.size(); i++) {
            check(rig.ports.commitTimes.get(i) - rig.ports.commitTimes.get(i - 1) >= 5000, "commits are at least 5 s apart");
        }
        String thirteenth = rig.apply(bodies[0]);
        same("refused:busy", thirteenth, "two shapes alternated every 6 s reach the limit at the 13th change");
        same("edges_b", rig.state2().goodSlot(), "the last verified shape stays");
        // The limit lifts as the oldest activation leaves the window.
        long oldest = rig.ports.commitTimes.get(0);
        rig.ports.clock = oldest + EdgesState.CHURN_WINDOW_MILLIS - 1;
        same("refused:busy", rig.apply(bodies[0]), "still busy while the oldest is inside the window");
        rig.ports.clock = oldest + EdgesState.CHURN_WINDOW_MILLIS + 1;
        same("applied", rig.apply(bodies[0]), "free again once the oldest has left");
        check(rig.ports.clock > start, "the clock moved");

        // Rollbacks count: a failed trial is two activations.
        Rig fails = new Rig();
        String[] distinct = new String[7];
        for (int i = 0; i < distinct.length; i++) {
            distinct[i] = "top=" + i + ",28,189,73 bottom=322,68 rt=124 rb=124 pad=37";
        }
        fails.ports.forcedMismatch = "no";
        for (int i = 0; i < 6; i++) {
            same("error:verify", fails.apply(distinct[i]), "failed trial " + (i + 1));
            fails.ports.clock += 6000;
        }
        same("refused:busy", fails.apply(distinct[6]), "six failed trials (12 activations) reach the limit");

        // Spacing: the second commit waits for the window, and a newer request replaces the waiting one.
        Rig wait = new Rig();
        wait.apply(ISLAND);
        long t = wait.ports.clock;
        String first = wait.send("a", ISLAND_RIGHT);
        same("applied", wait.state(), "an apply right after the first");
        check(wait.ports.clock - t >= 5000 - 1, "it waited for the 5 s window: " + (wait.ports.clock - t));
        // Newest replaces: the key changes while the apply waits.
        Rig replace = new Rig();
        replace.apply(ISLAND);
        int commits = replace.ports.count("commit");
        String second = String.format("%08x", 0x5000);
        String firstId = String.format("%08x", 0x4000);
        replace.ports.request = "v=1 n=" + firstId + " g=7 m=a " + ISLAND_RIGHT;
        replace.ports.onSleep = () -> {
            replace.ports.onSleep = null;
            replace.ports.request = "v=1 n=" + second + " g=8 m=a " + CORNERS;
        };
        replace.engine.run();
        for (String line : replace.ports.answers) {
            check(!line.contains("n=" + firstId) || line.endsWith("s=pending"), "the replaced request gets no final answer: " + line);
        }
        check(replace.ports.answer.contains("n=" + second) && replace.ports.answer.endsWith("s=applied"), "the newer request is applied: " + replace.ports.answer);
        same(commits + 1, replace.ports.count("commit"), "one commit for the two requests");
        // The commit times live in the state and are cleared at a boot.
        check(replace.state2().activations(replace.ports.clock) > 0, "activations are counted in the state");
        replace.ports.boot = "boot-2";
        replace.engine.onBoot();
        same(0, replace.state2().activations(replace.ports.clock), "cleared at boot");
        same(-1L, replace.state2().lastCommit(), "the last commit time is cleared at boot");
        check(replace.state2().goodSlot() != null, "the slot in force survives the boot");
    }

    // ---- checklist 6: slots
    private static void slots() {
        Rig rig = new Rig();
        // The first apply: no slot exists, nothing is unregistered, nothing disabled.
        same("applied", rig.apply(ISLAND), "the first apply");
        check(rig.ports.count("unregister") == 0, "no unregister on the first apply");
        check(rig.ports.log.contains("register edges_a"), "the first slot is edges_a");
        check(rig.ports.log.contains("commit +edges_a -null"), "one enable, and no disable of a slot that does not exist");
        // A good slot: the candidate is the other one, and the old one stays registered, disabled.
        rig.ports.clock += 6000;
        same("applied", rig.apply(ISLAND_RIGHT), "the second apply");
        check(rig.ports.log.contains("register edges_b") && rig.ports.log.contains("commit +edges_b -edges_a"), "the candidate is the other slot");
        check(rig.ports.slots.containsKey("edges_a") && !rig.ports.slots.get("edges_a").enabled, "the previous slot stays registered, disabled");
        same("edges_a", rig.state2().previousSlot(), "the previous slot is recorded");
        // A leftover candidate (the previous slot) is unregistered in a transaction of its own before it is registered.
        rig.ports.clock += 6000;
        rig.apply(CORNERS);
        int unregister = rig.ports.log.indexOf("unregister edges_a");
        int register = rig.ports.log.lastIndexOf("register edges_a");
        check(unregister >= 0 && unregister < register, "unregister, then register, each on its own");
        // Off: one transaction disables the enabled slot, which stays registered; off when off commits nothing.
        rig.ports.clock += 6000;
        same("off", rig.apply("off"), "off");
        check(rig.ports.enabledSlot() == null && rig.ports.slots.containsKey("edges_a"), "the slot stays, disabled");
        int before = rig.ports.log.size();
        same("off", rig.apply("off"), "off when off");
        check(noTransaction(rig, before), "off when already off commits nothing");
        // After off, the next apply is a first apply with a leftover slot.
        rig.ports.clock += 6000;
        same("applied", rig.apply(ISLAND), "an apply after off");
        // The trial record is written, and its write returned true, before the enable is sent.
        Rig failing = new Rig();
        failing.store.failFromCommit = 1;
        same("error:commit", failing.apply(ISLAND), "a trial that cannot be recorded");
        check(failing.ports.count("commit") == 0, "no enable is sent when the trial was not recorded");
        // A refused commit answers error:commit and leaves no trial.
        Rig refused = new Rig();
        refused.ports.failCommitNumber = 1;
        same("error:commit", refused.apply(ISLAND), "a commit the overlay manager refuses");
        same(null, refused.state2().trial(), "no trial after a refused commit");
        check(refused.ports.enabledSlot() == null, "nothing enabled");
        refused.ports.clock += 6000;
        same("applied", refused.apply(ISLAND), "the next request is not refused for it");
    }

    /** What must hold after a crash and a restart: the slot in force follows the overlay manager, no trial is left. */
    private static void consistent(Rig rig, String what) {
        EdgesState state = rig.state2();
        check(state.trial() == null, what + ": no trial is left");
        String enabled = rig.ports.enabledSlot();
        same(enabled, state.goodSlot(), what + ": the state follows the overlay manager");
        int enabledCount = 0;
        for (EdgesPorts.Slots s = rig.ports.slots(); ; ) {
            enabledCount += (s.enabledA ? 1 : 0) + (s.enabledB ? 1 : 0);
            break;
        }
        check(enabledCount <= 1, what + ": at most one slot is enabled");
    }

    /** A device that has put {@code prior} shapes in force, each in the other slot, with the clock moved on. */
    private static Rig after(int prior) {
        Rig rig = new Rig();
        String[] bodies = {ISLAND, ISLAND_RIGHT, CORNERS};
        for (int i = 0; i < prior; i++) {
            same("applied", rig.apply(bodies[i % 3]), "an earlier shape");
            rig.ports.clock += 6000;
        }
        return rig;
    }

    // ---- checklist 6 and 12: a crash at each step, and reconciliation
    private static void crashes() {
        String[] points = {"unregister", "register", "commit"};
        // What the next apply puts in force: a body no earlier apply used.
        final String next = "top=-3,28,189,73 bottom=322,68 rt=124 rb=124 pad=37";
        for (int prior = 0; prior <= 2; prior++) {
            for (String point : points) {
                for (int occurrence = 1; occurrence <= 2; occurrence++) {
                    Rig rig = after(prior);
                    String earlier = rig.ports.enabledSlot();
                    rig.ports.crashAfter = point;
                    rig.ports.crashOccurrence = occurrence;
                    boolean killed = false;
                    try {
                        rig.apply(next);
                    } catch (FakePorts.Crash crash) {
                        killed = true;
                    }
                    if (!killed) {
                        continue;
                    }
                    EdgesEngineTest.crashed++;
                    String what = "crash after " + point + " #" + occurrence + " with " + prior + " shapes before";
                    rig.ports.crashAfter = null;
                    rig.restart();
                    rig.engine.reconcile();
                    consistent(rig, what);
                    same(earlier, rig.ports.enabledSlot(), what + ": the slot that was in force is back (or off)");
                }
            }
            // A crash after each write of the durable state.
            for (int write = 1; write <= 6; write++) {
                Rig rig = after(prior);
                String earlier = rig.ports.enabledSlot();
                rig.store.crashAfterCommit = rig.store.commits + write;
                boolean killed = false;
                try {
                    rig.apply(next);
                } catch (FakePorts.Crash crash) {
                    killed = true;
                }
                rig.store.crashAfterCommit = 0;
                if (!killed) {
                    continue;
                }
                EdgesEngineTest.crashed++;
                String what = "crash after durable write #" + write + " with " + prior + " shapes before";
                rig.restart();
                rig.engine.reconcile();
                consistent(rig, what);
                // Either the shape was promoted before the crash, or the slot that was in force is back.
                String enabled = rig.ports.enabledSlot();
                if (rig.state2().goodBody() != null && rig.state2().goodBody().equals(canonical(next))) {
                    same(enabled, rig.state2().goodSlot(), what + ": the promoted shape is in force");
                } else {
                    same(earlier, enabled, what + ": the earlier shape is back");
                }
            }
        }
        check(EdgesEngineTest.crashed >= 19, "the crash matrix reached " + EdgesEngineTest.crashed + " steps");
        // Reconciliation from the recorded trial: the previous good slot is restored from the overlay manager's own
        // state, the body quarantined, and the first failure refuses it for the rest of the boot only.
        Rig rig = new Rig();
        rig.apply(ISLAND);
        rig.ports.clock += 6000;
        rig.ports.crashAfter = "commit";
        try {
            rig.apply(ISLAND_RIGHT);
            check(false, "the crash happens");
        } catch (FakePorts.Crash crash) {
            rig.ports.crashAfter = null;
        }
        check(rig.ports.enabledSlot().equals("edges_b"), "the candidate was enabled when the process was killed");
        rig.restart();
        rig.engine.run();
        same("edges_a", rig.ports.enabledSlot(), "the next process start restores the slot that was in force");
        rig.ports.clock += 6000;
        same("refused:quarantined", rig.apply(ISLAND_RIGHT), "the unfinished body is refused for the rest of the boot");
    }

    // ---- quarantine counts
    private static void quarantine() {
        Rig rig = new Rig();
        rig.apply(ISLAND);
        rig.ports.forcedMismatch = "no";
        rig.ports.clock += 6000;
        same("error:verify", rig.apply(ISLAND_RIGHT), "the first failure");
        same("refused:quarantined", rig.apply(ISLAND_RIGHT), "refused for the rest of that boot");
        // After the next boot one fresh request may try it again.
        rig.ports.boot = "boot-2";
        rig.engine.onBoot();
        rig.ports.clock += 6000;
        same("error:verify", rig.apply(ISLAND_RIGHT), "a fresh request after the boot is tried, and fails again");
        rig.ports.boot = "boot-3";
        rig.engine.onBoot();
        same("refused:quarantined", rig.apply(ISLAND_RIGHT), "a second failed trial quarantines it until the fingerprint changes");
        rig.ports.boot = "boot-4";
        rig.engine.onBoot();
        same("refused:quarantined", rig.apply(ISLAND_RIGHT), "still, boots later");
        // A new image lifts it.
        rig.ports.fingerprint = "fingerprint-2";
        rig.ports.forcedMismatch = null;
        rig.ports.clock += 6000;
        same("applied", rig.apply(ISLAND_RIGHT), "a new build fingerprint lifts the quarantine");
        // Off is never quarantined, and other bodies are not.
        same("applied", rig.apply(ISLAND), "another body");
    }

    // ---- checklist 7: user scope
    private static void userScope() {
        Rig rig = new Rig();
        rig.ports.user = 10;
        rig.ports.request = "v=1 n=3f9a01c2 g=1 m=a " + ISLAND;
        check(!rig.engine.shouldAct(), "an instance outside the system user does not act");
        rig.engine.run();
        rig.engine.onBoot();
        rig.engine.onBootCompleted();
        rig.engine.reconcile();
        check(rig.ports.log.isEmpty() && rig.ports.answers.isEmpty(), "arms nothing and writes nothing: " + rig.ports.log);
        check(rig.ports.slots.isEmpty(), "touches no overlay");
        check(rig.store.values.isEmpty() && rig.store.commits == 0, "touches no state");
    }

    // ---- boot answers and reconciliation of what is found
    private static void boot() {
        Rig rig = new Rig();
        rig.engine.onBoot();
        same("v=1 n=boot g=- d=off s=off", rig.ports.answer, "a reset instance with no slot answers off");
        rig.apply(ISLAND);
        String digest = EdgesRequest.digest(canonical(ISLAND));
        // An update with the data kept: the state and the slot are there.
        rig.restart();
        rig.ports.boot = "boot-2";
        rig.ports.answer = "";
        rig.engine.onBoot();
        same("v=1 n=boot g=- d=" + digest + " s=applied", rig.ports.answer, "applied, with the same digest, after a boot");
        // The later broadcast does not overwrite the answer to a host request.
        String hostAnswer = "v=1 n=0000000a g=3 d=" + digest + " s=applied";
        rig.ports.answer = hostAnswer;
        rig.engine.onBootCompleted();
        same(hostAnswer, rig.ports.answer, "a boot answer never replaces a request's answer");
        rig.ports.answer = "v=1 n=boot g=- d=off s=off";
        rig.engine.onBootCompleted();
        same("v=1 n=boot g=- d=" + digest + " s=applied", rig.ports.answer, "but replaces an earlier boot answer");
        // The state names a slot that the overlay manager no longer has (a reset overlay store, an instance copied).
        rig.ports.slots.clear();
        rig.restart();
        rig.ports.answer = "";
        rig.engine.onBoot();
        same("v=1 n=boot g=- d=off s=off", rig.ports.answer, "a slot in force that is gone answers off");
        same(null, rig.state2().goodSlot(), "and the state follows");
        // The overlay manager has a slot enabled that the state does not know (state lost, or a shell enabled it).
        Rig lost = new Rig();
        lost.apply(ISLAND);
        lost.store.values.clear();
        lost.restart();
        lost.ports.answer = "";
        lost.engine.onBoot();
        same("v=1 n=boot g=- d=- s=lost", lost.ports.answer, "an enabled slot of unknown body is not claimed as applied");
        same("edges_a", lost.state2().goodSlot(), "it is adopted as the slot in force");
        // The next apply then commits as new and replaces it.
        lost.ports.clock += 6000;
        same("applied", lost.apply(ISLAND), "an apply over a slot of unknown body");
        same("edges_b", lost.state2().goodSlot(), "into the other slot");
        // Both slots enabled (a shell): the one that is not in force is disabled.
        Rig both = new Rig();
        both.apply(ISLAND);
        both.ports.clock += 6000;
        both.apply(ISLAND_RIGHT);
        both.ports.slots.get("edges_a").enabled = true;
        both.restart();
        both.engine.reconcile();
        check(both.ports.slots.get("edges_b").enabled && !both.ports.slots.get("edges_a").enabled, "the slot in force stays, the other is disabled");
    }

    // ---- checklist 10: reach of the permission
    private static void reach() {
        Rig rig = new Rig();
        rig.apply(ISLAND);
        rig.ports.clock += 6000;
        rig.apply(CORNERS);
        rig.ports.clock += 6000;
        rig.apply("off");
        for (String entry : rig.ports.log) {
            if (entry.startsWith("register") || entry.startsWith("unregister")) {
                check(entry.endsWith(" edges_a") || entry.endsWith(" edges_b"), "only the two slots: " + entry);
            }
            if (entry.startsWith("commit")) {
                check(!entry.contains("edges_") || entry.matches("commit \\+(null|edges_[ab]) -(null|edges_[ab])"), "only the two slots: " + entry);
            }
        }
    }

    public static void main(String[] args) {
        answeredId();
        checks();
        verification();
        budgetAndChurn();
        slots();
        crashes();
        quarantine();
        userScope();
        boot();
        reach();
        System.out.println(checks + " checks, " + crashed + " killed runs");
        System.out.println("PASS");
    }
}
