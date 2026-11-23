// SPDX-License-Identifier: GPL-2.0-or-later
package android.kernarium.edges;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Map;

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
        // The persisted request is not asked again after a boot: the answered id outlives it.
        rig.ports.boot = "boot-2";
        rig.engine.onBoot();
        same(commits, rig.ports.count("commit"), "a boot never commits a request");
        int bootWrites = rig.ports.answers.size();
        rig.engine.run();
        same(commits, rig.ports.count("commit"), "a bare notification after a boot commits nothing");
        same(bootWrites, rig.ports.answers.size(), "and writes nothing, not even the old final answer");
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
        // A trial counts its enable and the rollback it may need, so the limit of 12 holds 11 changes that succeed.
        for (int i = 0; i < 11; i++) {
            same("applied", rig.apply(bodies[i % 2]), "change " + (i + 1));
            rig.ports.clock += 6000;
        }
        for (int i = 1; i < rig.ports.commitTimes.size(); i++) {
            check(rig.ports.commitTimes.get(i) - rig.ports.commitTimes.get(i - 1) >= 5000, "commits are at least 5 s apart");
        }
        String twelfth = rig.apply(bodies[1]);
        same("refused:busy", twelfth, "two shapes alternated every 6 s reach the limit at the 12th change");
        same("edges_a", rig.state2().goodSlot(), "the last verified shape stays");
        // The limit lifts as the oldest activation leaves the window.
        long oldest = rig.ports.commitTimes.get(0);
        rig.ports.clock = oldest + EdgesState.CHURN_WINDOW_MILLIS - 1;
        same("refused:busy", rig.apply(bodies[1]), "still busy while the oldest is inside the window");
        rig.ports.clock = oldest + EdgesState.CHURN_WINDOW_MILLIS + 1;
        same("applied", rig.apply(bodies[1]), "free again once the oldest has left");
        check(rig.ports.clock > start, "the clock moved");

        // A failed trial is two activations.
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
        wait.send("a", ISLAND_RIGHT);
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
        String boot = replace.ports.boot;
        check(replace.state2().activations(replace.ports.clock, boot) > 0, "activations are counted in the state");
        replace.ports.boot = "boot-2";
        replace.engine.onBoot();
        same(0, replace.state2().activations(replace.ports.clock, "boot-2"), "cleared at boot");
        same(-1L, replace.state2().lastCommit("boot-2", replace.ports.clock), "the last commit time is cleared at boot");
        check(replace.state2().goodSlot() != null, "the slot in force survives the boot");
    }

    /** The most activations the state ever held, over a run of trials that mix successes and failures. */
    private static int mostActivations(Rig rig, int trials, boolean failEvery, long step) {
        int most = 0;
        for (int i = 0; i < trials; i++) {
            rig.ports.forcedMismatch = failEvery && i % 3 == 2 ? "no" : null;
            rig.apply("top=" + (i % 40) + ",28,189,73 bottom=322,68 rt=124 rb=124 pad=37");
            most = Math.max(most, rig.state2().activations(rig.ports.clock, rig.ports.boot));
            rig.ports.clock += step;
        }
        return most;
    }

    // ---- review R2: every commit is counted before it is made, and the rollback is reserved
    private static void reservation() {
        String[] bodies = {ISLAND, ISLAND_RIGHT};
        // Ten changes in the window, then a trial that fails verification: enable and rollback make twelve.
        Rig ten = new Rig();
        for (int i = 0; i < 10; i++) {
            same("applied", ten.apply(bodies[i % 2]), "change " + (i + 1));
            ten.ports.clock += 6000;
        }
        same(10, ten.state2().activations(ten.ports.clock, ten.ports.boot), "ten changes are counted");
        ten.ports.forcedMismatch = "no";
        same("error:verify", ten.apply(CORNERS), "the eleventh shape fails verification");
        same(12, ten.state2().activations(ten.ports.clock, ten.ports.boot), "enable and rollback are both counted, twelve");
        check(ten.ports.enabledSlot() != null && ten.state2().trial() == null, "the rollback went through at the limit");
        ten.ports.forcedMismatch = null;
        ten.ports.clock += 6000;
        same("refused:busy", ten.apply(ISLAND), "and the next is refused");
        // Eleven in the window: a trial is not started, because its rollback would be the thirteenth.
        Rig eleven = new Rig();
        for (int i = 0; i < 11; i++) {
            same("applied", eleven.apply(bodies[i % 2]), "change " + (i + 1));
            eleven.ports.clock += 6000;
        }
        eleven.ports.forcedMismatch = "no";
        int commits = eleven.ports.count("commit");
        same("refused:busy", eleven.apply(CORNERS), "eleven changes: no trial is started");
        same(commits, eleven.ports.count("commit"), "no commit was made");
        same(11, eleven.state2().activations(eleven.ports.clock, eleven.ports.boot), "and none was counted");
        // Whatever the run, the window never holds more than twelve.
        check(mostActivations(new Rig(), 80, true, 6000) <= EdgesEngine.CHURN_LIMIT, "twelve is never passed");
        check(mostActivations(new Rig(), 80, false, 6000) <= EdgesEngine.CHURN_LIMIT, "twelve is never passed by changes that verify");
        // A kill after the enable and before anything else: the count is durable.
        for (int prior = 0; prior <= 3; prior++) {
            Rig killed = after(prior);
            int before = killed.state2().activations(killed.ports.clock, killed.ports.boot);
            killed.ports.crashAfter = "commit";
            boolean crashed = false;
            try {
                killed.apply("top=-3,28,189,73 bottom=322,68 rt=124 rb=124 pad=37");
            } catch (FakePorts.Crash crash) {
                crashed = true;
            }
            check(crashed, "the process is killed after the enable");
            killed.ports.crashAfter = null;
            killed.restart();
            same(before + EdgesState.TRIAL_COMMITS, killed.state2().activations(killed.ports.clock, killed.ports.boot),
                    "the enable that was made and the rollback that is owed are counted after the kill (" + prior + " before)");
            killed.engine.reconcile();
            same(before + EdgesState.TRIAL_COMMITS, killed.state2().activations(killed.ports.clock, killed.ports.boot),
                    "the rollback of the restart adds nothing");
        }
        // A commit the overlay manager refused changed nothing: it leaves no count behind.
        Rig refused = new Rig();
        refused.ports.failCommitNumber = 1;
        same("error:commit", refused.apply(ISLAND), "a refused enable");
        same(0, refused.state2().activations(refused.ports.clock, refused.ports.boot), "is not counted");
        // The shapes that verified leave the rollback they did not need.
        Rig plain = new Rig();
        plain.apply(ISLAND);
        same(1, plain.state2().activations(plain.ports.clock, plain.ports.boot), "a change that verified is one");
        // Off counts the commits it makes before it makes them.
        Rig off = new Rig();
        off.apply(ISLAND);
        off.ports.clock += 6000;
        same("off", off.apply("off"), "off");
        same(2, off.state2().activations(off.ports.clock, off.ports.boot), "the change and its off");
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
            for (int write = 1; write <= 9; write++) {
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

    // ---- review R6: the answer record is written before the property, and the id outlives the boot
    private static void answerRecord() {
        // A kill after the final answer was published and before anything else: the record is already there.
        Rig published = new Rig();
        published.ports.crashAfter = "answer";
        published.ports.crashOccurrence = 2;
        boolean killed = false;
        try {
            published.apply(ISLAND);
        } catch (FakePorts.Crash crash) {
            killed = true;
        }
        check(killed, "the process is killed after the final answer");
        published.ports.crashAfter = null;
        published.restart();
        String final_ = published.ports.answer;
        check(final_.endsWith("s=applied"), "the final answer was published");
        int commits = published.ports.count("commit");
        published.engine.run();
        same(1, writesPending(published), "an unchanged request is not answered pending again after the kill");
        same(final_, published.ports.answer, "and its answer stands");
        same(commits, published.ports.count("commit"), "and commits nothing");
        // A kill after the record was written and before the property: the next notification puts the answer back.
        Rig dry = new Rig();
        int before = dry.store.commits;
        dry.apply(ISLAND);
        int writes = dry.store.commits - before;
        Rig recorded = new Rig();
        recorded.store.crashAfterCommit = recorded.store.commits + writes;
        killed = false;
        try {
            recorded.apply(ISLAND);
        } catch (FakePorts.Crash crash) {
            killed = true;
        }
        check(killed, "the process is killed after the record");
        recorded.store.crashAfterCommit = 0;
        recorded.restart();
        check(recorded.ports.answer.endsWith("s=pending"), "the property still says pending");
        recorded.engine.run();
        check(recorded.ports.answer.endsWith("s=applied"), "the notification puts the final answer back");
        same(1, writesPending(recorded), "without asking again");
    }

    // ---- review R6: a reboot does not turn the persisted request into a new one
    private static void answeredAcrossBoot() {
        Rig rig = new Rig();
        String id = rig.send("a", ISLAND);
        String applied = rig.ports.answer;
        check(applied.contains("n=" + id), "the request was answered");
        // A shell disabled the slot, and the guest rebooted: the property is empty and the boot counter moved on.
        rig.ports.slots.get(EdgesEngine.SLOT_A).enabled = false;
        rig.ports.boot = "boot-2";
        rig.ports.answer = "";
        rig.restart();
        rig.engine.onBoot();
        same("v=1 n=boot g=- d=off s=off", rig.ports.answer, "the boot answer");
        int commits = rig.ports.count("commit");
        int writes = rig.ports.answers.size();
        for (int i = 0; i < 3; i++) {
            rig.engine.run();
            rig.engine.onBootCompleted();
        }
        same(commits, rig.ports.count("commit"), "a bare notification after the reboot commits nothing");
        same(writes, rig.ports.answers.size(), "writes nothing, and does not bring back the old answer");
        check(rig.ports.enabledSlot() == null, "the old shape is not enabled again");
        // The host's own request, with its own id, is taken.
        rig.ports.clock += 6000;
        same("applied", rig.apply(ISLAND), "a new request is taken");
        check(rig.ports.enabledSlot() != null, "and puts the shape in force");
        // The helper that died before it saw LOCKED_BOOT_COMPLETED: the commit times of the earlier boot do not delay
        // a change and do not count against it.
        Rig late = new Rig();
        String[] bodies = {ISLAND, ISLAND_RIGHT};
        for (int i = 0; i < 11; i++) {
            same("applied", late.apply(bodies[i % 2]), "change " + (i + 1));
            late.ports.clock += i == 10 ? 1000 : 6000;
        }
        same("refused:busy", late.apply(CORNERS), "eleven changes fill the window");
        late.ports.boot = "boot-2";
        late.restart();
        late.engine.onBootCompleted();
        long at = late.ports.clock;
        same("applied", late.apply(CORNERS), "the first change of the next boot is not held back by the earlier boot's count");
        check(late.ports.clock - at < 1000, "nor made to wait for the earlier boot's last commit: " + (late.ports.clock - at));
        // A stored time that is not in the past is no time.
        EdgesState state = late.state2();
        state.touchCommit(late.ports.clock + 100000, "boot-2");
        same(-1L, state.lastCommit("boot-2", late.ports.clock), "a commit time after now is ignored");
    }

    // ---- review R3: a successful off supersedes an outstanding trial, and a later change does not build on one
    private static void offSupersedes() {
        // A verified; B fails verification and its rollback is refused once: the trial stays.
        Rig rig = new Rig();
        same("applied", rig.apply(ISLAND), "A is in force");
        rig.ports.clock += 6000;
        rig.ports.forcedMismatch = "no";
        rig.ports.failCommitNumber = 3;
        same("error:verify", rig.apply(ISLAND_RIGHT), "B fails verification");
        rig.ports.forcedMismatch = null;
        check(rig.state2().trial() != null, "its rollback was refused, so the trial is recorded");
        same("edges_b", rig.ports.enabledSlot(), "B is still enabled");
        rig.ports.clock += 6000;
        same("off", rig.apply("off"), "the host asks for off and gets it");
        check(rig.ports.enabledSlot() == null, "nothing is enabled");
        same(null, rig.state2().trial(), "the trial is gone");
        rig.restart();
        rig.engine.reconcile();
        check(rig.ports.enabledSlot() == null, "the next process start enables nothing");
        same(null, rig.state2().goodSlot(), "and nothing is in force");
        // Off when nothing is enabled supersedes a trial too.
        Rig idle = new Rig();
        idle.apply(ISLAND);
        idle.ports.clock += 6000;
        idle.ports.forcedMismatch = "no";
        idle.ports.failCommitNumber = 3;
        idle.apply(ISLAND_RIGHT);
        idle.ports.forcedMismatch = null;
        idle.ports.slots.get(EdgesEngine.SLOT_B).enabled = false;
        idle.ports.clock += 6000;
        same("off", idle.apply("off"), "off with both slots disabled");
        idle.restart();
        idle.engine.reconcile();
        check(idle.ports.enabledSlot() == null, "and the restart does not bring the earlier shape back");
        // A change after the refused rollback restores first: it never rolls back to the shape that failed.
        Rig next = new Rig();
        next.apply(ISLAND);
        next.ports.clock += 6000;
        next.ports.forcedMismatch = "no";
        next.ports.failCommitNumber = 3;
        next.apply(ISLAND_RIGHT);
        next.ports.clock += 6000;
        same("error:verify", next.apply(CORNERS), "the next shape fails too");
        same("edges_a", next.ports.enabledSlot(), "and the rollback goes to the shape that was verified, not to B");
        same(canonical(ISLAND), next.state2().goodBody(), "which is the one in force");
        same(null, next.state2().trial(), "no trial is left");
    }

    // ---- review R7: a check reports drift and never repairs it
    private static void driftIsNotRepaired() {
        Rig rig = new Rig();
        rig.apply(ISLAND);
        rig.ports.clock += 6000;
        rig.apply(ISLAND_RIGHT);
        rig.ports.clock += 6000;
        rig.apply(CORNERS);
        String good = rig.ports.enabledSlot();
        String other = EdgesEngine.SLOT_A.equals(good) ? EdgesEngine.SLOT_B : EdgesEngine.SLOT_A;
        // The shell enables the other slot too, and the helper restarts.
        rig.ports.slots.get(other).enabled = true;
        rig.restart();
        int before = rig.ports.log.size();
        String id = rig.send("c", CORNERS);
        same("v=1 n=" + id + " g=" + rig.ids + " d=" + EdgesRequest.digest(canonical(CORNERS)) + " s=lost", rig.ports.answer,
                "the first check on a cold start answers lost");
        check(noTransaction(rig, before), "and changed nothing");
        check(rig.ports.slots.get(other).enabled, "the other slot is still enabled");
        // An apply puts it right, and only an apply.
        rig.ports.clock += 6000;
        same("applied", rig.apply(CORNERS), "the apply that repairs");
        int enabled = 0;
        for (EdgesPorts.Slots s = rig.ports.slots(); ; ) {
            enabled = (s.enabledA ? 1 : 0) + (s.enabledB ? 1 : 0);
            break;
        }
        same(1, enabled, "one slot is enabled afterwards");
        // A recorded trial is still restored at a start, whatever the first request is.
        Rig tried = new Rig();
        tried.apply(ISLAND);
        tried.ports.clock += 6000;
        tried.ports.crashAfter = "commit";
        try {
            tried.apply(ISLAND_RIGHT);
        } catch (FakePorts.Crash crash) {
            tried.ports.crashAfter = null;
        }
        tried.restart();
        tried.send("c", ISLAND);
        same("applied", tried.state(), "a check after a kill in a trial restores first and then verifies");
        same("edges_a", tried.ports.enabledSlot(), "the slot that was in force is back");
    }

    // ---- review R8: an off request is answered with d=off, the pending answer too
    private static void offAnswers(Map<String, String> golden) {
        String pendingOff = golden.get("pending-off");
        String off = golden.get("off");
        check(pendingOff != null && off != null, "the fixture has the off answers");
        for (boolean enabled : new boolean[] {true, false}) {
            Rig rig = new Rig();
            if (enabled) {
                rig.apply(ISLAND);
                rig.ports.clock += 6000;
            }
            rig.ports.answers.clear();
            rig.ports.request = "v=1 n=0a0b0c0d g=2 m=a off";
            rig.engine.run();
            same(Arrays.asList(pendingOff, off), rig.ports.answers, "the lines of an apply of off (" + (enabled ? "a slot in force" : "nothing in force") + ")");
        }
        Rig idle = new Rig();
        idle.ports.request = "v=1 n=0a0b0c0d g=2 m=c off";
        idle.engine.run();
        same(Arrays.asList(pendingOff, off), idle.ports.answers, "the lines of a check of off with nothing in force");
        Rig held = new Rig();
        held.apply(ISLAND);
        held.ports.answers.clear();
        held.ports.request = "v=1 n=0a0b0c0d g=2 m=c off";
        held.engine.run();
        same(Arrays.asList(pendingOff, "v=1 n=0a0b0c0d g=2 d=off s=lost"), held.ports.answers, "a check of off with a slot in force");
        // Everything else keeps the digest of its body.
        Rig body = new Rig();
        body.ports.request = "v=1 n=0a0b0c0d g=2 m=a " + ISLAND;
        body.engine.run();
        same("v=1 n=0a0b0c0d g=2 d=" + EdgesRequest.digest(canonical(ISLAND)) + " s=applied", body.ports.answer, "a body's answer names its digest");
    }

    // ---- review M1: the display changes its mode while a request is verified
    private static void modeChanges() {
        EdgesShape.Display shorter = new EdgesShape.Display(804, 1700, 320);
        // During the verification of an apply.
        Rig rig = new Rig();
        rig.ports.onRead = () -> rig.ports.display = shorter;
        same("applied", rig.apply(ISLAND), "a resize during the verification is not a failed shape");
        same(canonical(ISLAND), rig.state2().goodBody(), "the shape is in force");
        rig.ports.clock += 6000;
        rig.ports.display = new EdgesShape.Display(804, 1748, 320);
        rig.ports.onRead = null;
        same("applied", rig.apply(ISLAND_RIGHT), "and nothing is quarantined");
        rig.ports.clock += 6000;
        same("applied", rig.apply(ISLAND), "the body that was applied during the resize can be applied again");
        // During a check.
        Rig check = new Rig();
        check.apply(ISLAND);
        check.ports.onRead = () -> check.ports.display = shorter;
        check.send("c", ISLAND);
        same("applied", check.state(), "a check that a resize lands in is not lost");
        // A mode that does not take the body ends the apply without a quarantine.
        Rig illegal = new Rig();
        illegal.ports.onRead = () -> illegal.ports.display = new EdgesShape.Display(1668, 2420, 320);
        same("refused:range", illegal.apply(ISLAND), "a body that does not fit the mode the display changed to");
        check(illegal.ports.enabledSlot() == null, "it is rolled back");
        same(null, illegal.state2().trial(), "no trial is left");
        illegal.ports.onRead = null;
        illegal.ports.display = new EdgesShape.Display(804, 1748, 320);
        illegal.ports.clock += 6000;
        same("applied", illegal.apply(ISLAND), "and the body is not quarantined");
        // The mode changes while the commit waits for its budget.
        Rig waiting = new Rig();
        waiting.apply(ISLAND);
        waiting.ports.onSleep = () -> {
            waiting.ports.onSleep = null;
            waiting.ports.display = shorter;
        };
        same("applied", waiting.apply(ISLAND_RIGHT), "a resize during the wait for the budget");
        // Review F4: the last readings of a verification are two modes that take no island, one after the other.
        Rig racing = new Rig();
        racing.ports.perturb = observed -> observed.padding += 9;
        boolean[] armed = new boolean[1];
        long started = racing.ports.clock;
        racing.ports.onPoll = () -> {
            if (!armed[0] && racing.ports.clock >= started + 4800) {
                armed[0] = true;
                racing.ports.onRead = () -> {
                    racing.ports.display = new EdgesShape.Display(1748, 804, 320);
                    racing.ports.onRead = () -> {
                        racing.ports.display = new EdgesShape.Display(1800, 900, 320);
                        racing.ports.onRead = null;
                    };
                };
            }
        };
        same("refused:range", racing.apply(ISLAND), "a display that is changing its mode at the end of the time gives no verdict");
        check(racing.ports.enabledSlot() == null, "the candidate is rolled back");
        racing.ports.onPoll = null;
        racing.ports.perturb = null;
        racing.ports.display = new EdgesShape.Display(804, 1748, 320);
        racing.ports.clock += 6000;
        same("applied", racing.apply(ISLAND), "and the body is not quarantined: it is applied again");
        // The width goes from 804 to 805 under an overlay that is still settling: a resize, not the body's failure.
        Rig parity = new Rig();
        parity.ports.perturb = observed -> observed.padding += 9;
        parity.ports.onPoll = () -> parity.ports.display = new EdgesShape.Display(805, 1748, 320);
        same("refused:range", parity.apply(ISLAND), "a resize that does not show the shape is inconclusive");
        parity.ports.onPoll = null;
        parity.ports.perturb = null;
        parity.ports.display = new EdgesShape.Display(804, 1748, 320);
        parity.ports.clock += 6000;
        same("applied", parity.apply(ISLAND), "and does not quarantine the body");
        // The same mismatch on a display that stays in its mode is the body's failure, which is quarantined.
        Rig steady = new Rig();
        steady.ports.perturb = observed -> observed.padding += 9;
        same("error:verify", steady.apply(ISLAND), "a shape the display does not show in the mode it was built for fails");
        steady.ports.perturb = null;
        steady.ports.clock += 6000;
        same("refused:quarantined", steady.apply(ISLAND), "and is quarantined");
        // Turned displays follow the same rule.
        Rig turned = new Rig();
        turned.ports.rotation = 1;
        turned.ports.onRead = () -> turned.ports.display = shorter;
        same("applied", turned.apply(ISLAND), "a resize of a display that is turned");
    }

    // ---- review R1: the status bar keeps room whatever the shape
    private static void room() {
        EdgesShape.Display eight = new EdgesShape.Display(800, 1600, 320);
        Rig rig = new Rig();
        rig.ports.display = eight;
        same("refused:range", rig.apply("top=- bottom=- rt=400 rb=400 pad=400"), "radii and padding that fill the width, with no piece");
        same("refused:range", rig.apply("top=- bottom=322,68 rt=400 rb=400 pad=400"), "the same with a band");
        same("refused:range", rig.apply("top=- bottom=- rt=300 rb=300 pad=201"), "a padding that leaves less than half the width");
        same("applied", rig.apply("top=- bottom=- rt=300 rb=300 pad=200"), "a padding that leaves half the width");
        rig.ports.clock += 6000;
        same("applied", rig.apply("top=- bottom=322,68 rt=300 rb=300 pad=200"), "and with a band");
        check(rig.ports.enabledSlot() != null, "it is in force");
        // The room is judged on the pixels the piece has: a centred piece is widened by a pixel on an odd difference,
        // which takes half a pixel from each side.
        EdgesShape.Display odd = new EdgesShape.Display(801, 1600, 320);
        EdgesRequest.Body body = EdgesRequest.parse("v=1 n=00000000 g=1 m=a top=0,0,300,10 bottom=- rt=100 rb=100 pad=" + 100).body;
        check(EdgesShape.legal(body, odd), "a centred piece with room on both sides");
        EdgesRequest.Body tight = EdgesRequest.parse("v=1 n=00000000 g=1 m=a top=0,0,400,10 bottom=- rt=100 rb=100 pad=100").body;
        EdgesShape.Shape shape = EdgesShape.build(tight, odd);
        check(shape != null && shape.top[2] - shape.top[0] == 401, "the piece is widened to 401 on an odd display");
        check(!EdgesShape.legal(EdgesRequest.parse("v=1 n=00000000 g=1 m=a top=r:0,0,401,10 bottom=- rt=0 rb=0 pad=0").body, odd),
                "an edge piece of 401 leaves 400 of 801, less than half");
        check(EdgesShape.legal(EdgesRequest.parse("v=1 n=00000000 g=1 m=a top=r:0,0,400,10 bottom=- rt=0 rb=0 pad=0").body, odd),
                "an edge piece of 400 leaves 401");
    }

    // ---- review R1 (second round): the status bar of a display that turns is as wide as its short side
    private static void roomTurned() {
        // 1748x804 at rotation 0 is 804 wide when turned a quarter: a padding of 402 on each side leaves it no content.
        Rig rig = new Rig();
        rig.ports.display = new EdgesShape.Display(1748, 804, 320);
        rig.ports.rotation = 1;
        same("refused:range", rig.apply("top=- bottom=- rt=402 rb=402 pad=402"), "radii and padding that fill the turned bar");
        same("refused:range", rig.apply("top=- bottom=- rt=202 rb=202 pad=202"), "a padding that leaves a turned bar less than half");
        same("applied", rig.apply("top=- bottom=- rt=201 rb=201 pad=201"), "a padding that leaves it half");
        // The same display not turned is judged the same: the rule does not depend on the rotation it is read in.
        Rig straight = new Rig();
        straight.ports.display = new EdgesShape.Display(1748, 804, 320);
        same("refused:range", straight.apply("top=- bottom=- rt=402 rb=402 pad=402"), "and at rotation 0");
        // A display taller than wide keeps its width as the short side.
        Rig tall = new Rig();
        same("refused:range", tall.apply("top=- bottom=- rt=402 rb=402 pad=402"), "a phone");
    }

    // ---- review N2: an unverified shape is never left enabled because the window says busy
    private static void offUsesTheReservation() {
        String[] bodies = {ISLAND, ISLAND_RIGHT};
        Rig rig = new Rig();
        for (int i = 0; i < 10; i++) {
            same("applied", rig.apply(bodies[i % 2]), "change " + (i + 1));
            rig.ports.clock += 6000;
        }
        // The eleventh shape fails verification and the overlay manager refuses its rollback once.
        rig.ports.forcedMismatch = "no";
        rig.ports.failCommitNumber = 12;
        same("error:verify", rig.apply(CORNERS), "the trial fails verification");
        rig.ports.forcedMismatch = null;
        check(rig.state2().trial() != null, "its rollback was refused, so the trial is recorded");
        check(rig.ports.enabledSlot() != null, "and the unverified shape is enabled");
        same(12, rig.state2().activations(rig.ports.clock, rig.ports.boot), "the window holds the enable and the reserved rollback");
        rig.ports.clock += 6000;
        same("off", rig.apply("off"), "an off disables it with the commit the rollback reserved");
        check(rig.ports.enabledSlot() == null, "nothing is enabled");
        same(null, rig.state2().trial(), "and the trial is gone");
        same(12, rig.state2().activations(rig.ports.clock, rig.ports.boot), "no commit beyond the twelve was counted");
        // The same when the commit of the off is refused once: the reservation stays, and a second off goes through.
        Rig again = new Rig();
        for (int i = 0; i < 10; i++) {
            again.apply(bodies[i % 2]);
            again.ports.clock += 6000;
        }
        again.ports.forcedMismatch = "no";
        again.ports.failCommitNumber = 12;
        again.apply(CORNERS);
        again.ports.forcedMismatch = null;
        again.ports.failCommitNumber = 13;
        again.ports.clock += 6000;
        same("error:commit", again.apply("off"), "the off's commit is refused");
        same(12, again.state2().activations(again.ports.clock, again.ports.boot), "and it counted nothing more");
        again.ports.clock += 6000;
        same("off", again.apply("off"), "the next off goes through");
        check(again.ports.enabledSlot() == null, "and nothing is enabled");
        // Without a trial an off at the limit still needs a commit of its own.
        Rig plain = new Rig();
        for (int i = 0; i < 11; i++) {
            plain.apply(bodies[i % 2]);
            plain.ports.clock += 6000;
        }
        same("off", plain.apply("off"), "the twelfth commit is an off");
        plain.ports.clock += 6000;
        same("refused:busy", plain.apply(ISLAND), "the thirteenth is refused");
    }

    // ---- review N1: a quarantine that the recovery made is seen before the same body is tried again
    private static void quarantineAfterRecovery() {
        Rig rig = new Rig();
        same("applied", rig.apply(ISLAND), "A is in force");
        rig.ports.clock += 6000;
        rig.ports.forcedMismatch = "no";
        rig.ports.failCommitNumber = 3;
        same("error:verify", rig.apply(ISLAND_RIGHT), "B fails verification and its rollback is refused");
        rig.ports.forcedMismatch = null;
        check(rig.state2().trial() != null, "the trial is recorded");
        rig.ports.clock += 6000;
        // The same body again, in the same process: the recovery quarantines it before it could be tried.
        same("refused:quarantined", rig.apply(ISLAND_RIGHT), "the body whose trial the recovery ended is refused");
        same("edges_a", rig.ports.enabledSlot(), "the shape that was verified is back");
        same(canonical(ISLAND), rig.state2().goodBody(), "and in force");
        same(null, rig.state2().trial(), "no trial is left");
        // A check of that body reports the same.
        rig.ports.clock += 6000;
        rig.send("c", ISLAND_RIGHT);
        same("refused:quarantined", rig.state(), "a check of it too");
    }

    // ---- review R3/R6 (second round): a failed durable write is a failure, never `applied` or `off`
    private static void failedWrites() {
        // The final record of an apply cannot be written: the host is told so, and the request stays open.
        Rig rig = new Rig();
        rig.apply(ISLAND);
        rig.ports.clock += 6000;
        rig.store.failWhenKey = "answered.id";
        same("error:commit", rig.apply(ISLAND_RIGHT), "the answer of an apply whose record failed");
        same("edges_b", rig.ports.enabledSlot(), "the shape is in force all the same");
        int commits = rig.ports.count("commit");
        rig.store.failWhenKey = null;
        rig.restart();
        rig.engine.run();
        same("applied", rig.state(), "the next notification of the same request is answered from what holds");
        same(commits, rig.ports.count("commit"), "and commits nothing");
        // An off whose record cannot be written is not answered off.
        Rig off = new Rig();
        off.apply(ISLAND);
        off.ports.clock += 6000;
        off.ports.forcedMismatch = "no";
        off.ports.failCommitNumber = 3;
        off.apply(ISLAND_RIGHT);
        off.ports.forcedMismatch = null;
        check(off.state2().trial() != null, "a trial is outstanding");
        off.ports.clock += 6000;
        off.store.failWhenKey = "good.slot";
        same("error:commit", off.apply("off"), "an off whose record failed answers an error");
        off.store.failWhenKey = null;
        off.restart();
        off.ports.clock += 6000;
        off.engine.reconcile();
        same("edges_a", off.ports.enabledSlot(), "the restart restores what the host was last told stood: the verified shape");
        // Off with no slot enabled settles the trial the same way, and fails the same way.
        Rig idle = new Rig();
        idle.apply(ISLAND);
        idle.ports.clock += 6000;
        idle.ports.forcedMismatch = "no";
        idle.ports.failCommitNumber = 3;
        idle.apply(ISLAND_RIGHT);
        idle.ports.forcedMismatch = null;
        idle.ports.slots.get(EdgesEngine.SLOT_B).enabled = false;
        idle.ports.clock += 6000;
        idle.store.failWhenKey = "good.slot";
        same("error:commit", idle.apply("off"), "off with both slots disabled and no record");
        idle.store.failWhenKey = null;
        idle.ports.clock += 6000;
        same("off", idle.apply("off"), "and with the record it is off");
        same(null, idle.state2().trial(), "the trial is gone");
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
        // Both slots enabled (a shell): nothing is repaired at a start, and the boot answer does not claim it applied.
        Rig both = new Rig();
        both.apply(ISLAND);
        both.ports.clock += 6000;
        both.apply(ISLAND_RIGHT);
        both.ports.slots.get("edges_a").enabled = true;
        both.restart();
        both.ports.answer = "";
        both.engine.onBoot();
        check(both.ports.slots.get("edges_b").enabled && both.ports.slots.get("edges_a").enabled, "a start leaves what a shell enabled alone");
        same("v=1 n=boot g=- d=- s=lost", both.ports.answer, "and says lost, not applied");
        same("edges_b", both.state2().goodSlot(), "the slot in force is still the recorded one");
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

    /** The answer lines of the golden fixture, by name. */
    private static Map<String, String> goldenAnswers() throws IOException {
        Map<String, String> lines = new HashMap<>();
        for (String text : Files.readAllLines(Paths.get(System.getProperty("edges.golden")), StandardCharsets.UTF_8)) {
            String[] f = text.split("\t", -1);
            if (f.length >= 7 && f[0].equals("answer")) {
                lines.put(f[1], f[6]);
            }
        }
        return lines;
    }

    public static void main(String[] args) throws IOException {
        answeredId();
        answerRecord();
        answeredAcrossBoot();
        checks();
        driftIsNotRepaired();
        verification();
        modeChanges();
        room();
        roomTurned();
        offUsesTheReservation();
        quarantineAfterRecovery();
        failedWrites();
        budgetAndChurn();
        reservation();
        slots();
        crashes();
        offSupersedes();
        offAnswers(goldenAnswers());
        quarantine();
        userScope();
        boot();
        reach();
        System.out.println(checks + " checks, " + crashed + " killed runs");
        System.out.println("PASS");
    }
}
