// SPDX-License-Identifier: GPL-2.0-or-later
package android.kernarium.edges;

/**
 * The helper takes over what the overlay manager did at boot ({@link EdgesEngine}'s adoption): the record follows the boot's
 * shape with no commit, so that the host's first request for that shape only verifies, a later request for another shape is an
 * ordinary apply (a trial in {@code edges_b}, with {@code edges_a} disabled in the same transaction, and a rollback to
 * {@code edges_a}), and a boot that was told nothing leaves everything off. The overlay manager's step is
 * {@link FakePorts#frameworkBoot}; the guard of the boot-loop is {@link EdgesBootTest}'s.
 */
public final class EdgesAdoptTest {
    /** The island of the golden file on the 804 x 1748 display at 320 dpi, as the host states it at boot and as the host requests it. */
    private static final String VALUE = "1/804x1748/0,28,189,73/322,68/124/124/37";
    private static final String ISLAND = Rig.ISLAND;
    private static final String ISLAND_RIGHT = Rig.ISLAND_RIGHT;
    private static final String CORNERS = Rig.CORNERS;
    private static final String VALUE_RIGHT = "1/804x1748/3,28,189,73/322,68/124/124/37";
    private static final String A = EdgesEngine.SLOT_A;
    private static final String B = EdgesEngine.SLOT_B;

    private static int checks;

    private static void check(boolean condition, String what) {
        checks++;
        if (!condition) {
            throw new AssertionError(what);
        }
    }

    private static void same(Object expected, Object actual, String what) {
        check(expected == null ? actual == null : expected.equals(actual), what + ": expected <" + expected + "> but was <" + actual + ">");
    }

    private static String digest(String body) {
        return EdgesRequest.digest(Rig.canonical(body));
    }

    /** A new boot of the same device: another process, another boot token, no answer yet, the overlay manager's step made. */
    private static void boot(Rig rig, String token, String value) {
        rig.restart();
        rig.ports.boot = token;
        rig.ports.answer = "";
        rig.ports.frameworkBoot(value);
        rig.sentBodies.put(digest(ISLAND), Rig.canonical(ISLAND));
        rig.sentBodies.put(digest(ISLAND_RIGHT), Rig.canonical(ISLAND_RIGHT));
    }

    private static int transactions(Rig rig) {
        return rig.ports.count("commit") + rig.ports.count("register") + rig.ports.count("unregister");
    }

    /** The boot answer is applied, the record holds the boot's shape in edges_a, and the helper changed nothing. */
    private static void adopts() {
        Rig rig = new Rig();
        boot(rig, "boot-1", VALUE);
        same("applied:" + digest(ISLAND), rig.ports.bootResult, "the overlay manager's result");
        rig.engine.onBoot();
        same("v=1 n=boot g=- d=" + digest(ISLAND) + " s=applied", rig.ports.answer, "the boot answer names the boot's shape");
        rig.bootAnswerIsHonest("adopted");
        same(0, transactions(rig), "the helper registered, removed and committed nothing");
        same(EdgesState.Phase.ACTIVE, rig.durable.phase(), "the record says a shape is in force");
        same(A, rig.durable.goodSlot(), "in edges_a");
        same(Rig.canonical(ISLAND), rig.durable.goodBody(), "with the boot's body");
        same("boot-1", rig.durable.adoptedBoot(), "and the boot is recorded");
        same(0, rig.durable.activeCount(rig.ports.clock, "boot-1"), "the boot's budget of changes is untouched");
        // The host's first request is for the same shape: it only verifies.
        rig.send("a", ISLAND);
        same("applied", rig.state(), "the host's first request is applied");
        same(0, transactions(rig), "with no overlay change after the boot's own step");
        same(0, rig.durable.activeCount(rig.ports.clock, "boot-1"), "and no cost to the budget");
        // Spelled another way the same body is the same shape (leading zeros and the explicit anchor).
        rig.send("a", "top=c:0,028,189,073 bottom=322,68 rt=124 rb=124 pad=37");
        same("applied", rig.state(), "the same body spelled another way");
        same(0, transactions(rig), "is no change either");
        rig.invariants("adopted and asked", true);
        // The later boot broadcast says the same, and the exchange does not become a second adoption.
        rig.engine.onBootCompleted();
        check(rig.ports.answer.endsWith("s=applied"), "the later boot broadcast leaves the host's answer");
        same(0, transactions(rig), "and changes nothing");
    }

    /** The first request is for another shape: an ordinary apply, a trial in edges_b with edges_a disabled in the same transaction. */
    private static void anotherShape() {
        Rig rig = new Rig();
        boot(rig, "boot-1", VALUE);
        rig.engine.onBoot();
        rig.send("a", ISLAND_RIGHT);
        same("applied", rig.state(), "another shape is applied");
        same(B, rig.durable.goodSlot(), "in the slot that was not in force");
        same(Rig.canonical(ISLAND_RIGHT), rig.durable.goodBody(), "with its body");
        check(rig.ports.slots().enabled(B) && !rig.ports.slots().enabled(A), "edges_b is enabled and edges_a is not");
        same(1, rig.ports.count("commit"), "in one commit");
        same("commit +edges_b -edges_a", rig.ports.log.get(rig.ports.log.lastIndexOf("commit +edges_b -edges_a")), "that enables edges_b and disables edges_a");
        // Nothing brings the boot's value back within the boot: the helper's own process restarting is not a boot.
        rig.restart();
        rig.ports.answer = "";
        rig.engine.onBoot();
        same(B, rig.durable.goodSlot(), "a restart of the helper in the same boot keeps what a request put in force");
        same(Rig.canonical(ISLAND_RIGHT), rig.durable.goodBody(), "and its body");
        same("v=1 n=boot g=- d=" + digest(ISLAND_RIGHT) + " s=applied", rig.ports.answer, "and answers it");
        rig.bootAnswerIsHonest("restarted");
        // Off disables both.
        rig.ports.clock += 6000;
        same("off", rig.apply("off"), "off");
        check(!rig.ports.slots().enabled(A) && !rig.ports.slots().enabled(B), "disables both slots");
        rig.invariants("another shape", true);
    }

    /** A trial in edges_b that fails is rolled back to edges_a, with the boot's body in the record. */
    private static void rollsBackToTheBootShape() {
        Rig rig = new Rig();
        boot(rig, "boot-1", VALUE);
        rig.engine.onBoot();
        rig.ports.forcedMismatch = "the display shows something else";
        rig.send("a", ISLAND_RIGHT);
        rig.ports.forcedMismatch = null;
        same("error:verify", rig.state(), "a shape the display does not show fails");
        rig.mayBeQuarantined.add(Rig.canonical(ISLAND_RIGHT));
        check(rig.ports.slots().enabled(A) && !rig.ports.slots().enabled(B), "the boot's slot is back and the trial's is off");
        same(A, rig.durable.goodSlot(), "edges_a is in force again");
        same(Rig.canonical(ISLAND), rig.durable.goodBody(), "with the boot's body");
        check(rig.quarantined(ISLAND_RIGHT), "the failed body is quarantined");
        check(!rig.quarantined(ISLAND), "and the boot's is not");
        rig.ports.clock += 6000;
        int before = transactions(rig);
        rig.send("a", ISLAND);
        same("applied", rig.state(), "the boot's shape is still applied");
        same(before, transactions(rig), "and verifying it changes nothing");
        rig.invariants("rolled back", true);
    }

    /** A boot that was told nothing, or told something that was refused, leaves both slots off and the record off. */
    private static void noneAndInvalid() {
        for (String value : new String[] {"", "garbage", "1/780x1688/-/-/0/0/0", "1/804x1748/0,28,189,73/322,68/124/124/37/", "x"}) {
            Rig rig = new Rig();
            // A shape that a run of an earlier boot left in force, in the slot that is not the boot's.
            rig.apply(ISLAND);
            rig.ports.clock += 6000;
            rig.apply(ISLAND_RIGHT);
            same(B, rig.durable.goodSlot(), "an earlier run left edges_b in force");
            int commits = rig.ports.count("commit");
            boot(rig, "boot-2", value);
            String state = rig.ports.bootResult;
            check(state.equals("none") || state.startsWith("invalid:"), "the result of <" + value + "> is " + state);
            rig.engine.onBoot();
            same("v=1 n=boot g=- d=off s=off", rig.ports.answer, "<" + value + "> leaves the boot answering off");
            same(commits, rig.ports.count("commit"), "and the helper commits nothing for <" + value + ">");
            same(EdgesState.Phase.OFF, rig.durable.phase(), "the record is off for <" + value + ">");
            same(null, rig.durable.goodSlot(), "with no slot in force");
            check(!rig.ports.slots().enabled(A) && !rig.ports.slots().enabled(B), "both slots are off");
            same("boot-2", rig.durable.adoptedBoot(), "the boot is recorded for <" + value + ">");
            // The host's first request for a shape is an ordinary apply, which the boot's step did not count.
            rig.ports.clock += 6000;
            rig.send("a", ISLAND);
            same("applied", rig.state(), "an apply after <" + value + ">");
            rig.invariants("none or invalid", true);
        }
    }

    /** A trial that a stop cut short: its body is quarantined as it would be, unless it is the boot's own shape. */
    private static void cutShortTrial() {
        for (boolean own : new boolean[] {false, true}) {
            Rig rig = new Rig();
            rig.apply(ISLAND);
            String trialBody = Rig.canonical(own ? ISLAND : ISLAND_RIGHT);
            // The state a stop leaves: a trial recorded and enabled in edges_b, a is the shape that was in force.
            check(rig.durable.tx().phase(EdgesState.Phase.VERIFYING)
                    .trial(new EdgesState.Trial(B, trialBody, "0000000a", A, Rig.canonical(ISLAND), EdgesState.Outcome.NONE)).commit(),
                    "the trial is recorded");
            boot(rig, "boot-2", VALUE);
            rig.engine.onBoot();
            same(EdgesState.Phase.ACTIVE, rig.durable.phase(), "the record is settled by the boot's shape (own " + own + ")");
            same(A, rig.durable.goodSlot(), "in edges_a (own " + own + ")");
            same(null, rig.durable.trial() == null ? null : "trial", "the trial is cleared (own " + own + ")");
            same(!own, rig.quarantined(trialBody), "the quarantine of the cut-short trial (own " + own + ")");
            if (!own) {
                rig.mayBeQuarantined.add(trialBody);
            }
            rig.ports.clock += 6000;
            int before = transactions(rig);
            rig.send("a", own ? ISLAND : ISLAND_RIGHT);
            same(own ? "applied" : "refused:quarantined", rig.state(), "the request for the trial's body (own " + own + ")");
            same(before, transactions(rig), "and it changes nothing (own " + own + ")");
            rig.quarantinesAreEarned("cut short", ISLAND, ISLAND_RIGHT);
            rig.invariants("cut short", true);
        }
    }

    /** Owed work that a boot's step supersedes: a rollback or an off that the record owed is not done over the boot's shape. */
    private static void owedWork() {
        for (EdgesState.Phase owed : new EdgesState.Phase[] {EdgesState.Phase.NEEDS_ROLLBACK, EdgesState.Phase.NEEDS_OFF,
                EdgesState.Phase.DISABLING_OFF, EdgesState.Phase.CLEANING_STRAY, EdgesState.Phase.ROLLING_BACK}) {
            for (String value : new String[] {VALUE, ""}) {
                Rig rig = new Rig();
                rig.apply(ISLAND);
                EdgesState.Tx tx = rig.durable.tx().phase(owed);
                if (owed == EdgesState.Phase.NEEDS_ROLLBACK || owed == EdgesState.Phase.ROLLING_BACK) {
                    tx.trial(new EdgesState.Trial(B, Rig.canonical(ISLAND_RIGHT), "0000000b", A, Rig.canonical(ISLAND), EdgesState.Outcome.FAILED));
                }
                check(tx.commit(), "an owed " + owed);
                boot(rig, "boot-2", value);
                int before = transactions(rig);
                rig.engine.onBoot();
                same(before, transactions(rig), "an owed " + owed + " is not worked off over the boot's step (" + (value.isEmpty() ? "none" : "value") + ")");
                same(value.isEmpty() ? EdgesState.Phase.OFF : EdgesState.Phase.ACTIVE, rig.durable.phase(), "the boot's step settles " + owed);
                same(value.isEmpty() ? null : A, rig.durable.goodSlot(), "the slot in force after " + owed);
                same(null, rig.durable.fallbackSlot(), "no fallback after " + owed);
                same(null, rig.durable.trial() == null ? null : "trial", "no trial after " + owed);
                rig.invariants("owed", true);
            }
        }
    }

    /** What is not taken over: no result, a result that the slots or the value contradict, a record that cannot be read. */
    private static void notAdopted() {
        // An overlay manager with no such step (an older image): nothing is told, and the record follows the slots as before.
        Rig older = new Rig();
        older.apply(ISLAND);
        older.restart();
        older.ports.boot = "boot-2";
        older.ports.answer = "";
        older.engine.onBoot();
        same(null, older.durable.adoptedBoot(), "no result, no adoption");
        same("v=1 n=boot g=- d=" + digest(ISLAND) + " s=applied", older.ports.answer, "an older image answers as it did");
        same(Rig.canonical(ISLAND), older.durable.goodBody(), "and keeps what a run left");
        // The result says applied and edges_a is not enabled (the overlay manager failed after it said so).
        Rig failed = new Rig();
        failed.restart();
        failed.ports.boot = "boot-1";
        failed.ports.bootValue = VALUE;
        failed.ports.bootResult = "applied:" + digest(ISLAND);
        failed.engine.onBoot();
        same("v=1 n=boot g=- d=off s=off", failed.ports.answer, "a result the slots contradict is not claimed");
        same(EdgesState.Phase.OFF, failed.durable.phase(), "the record stays off");
        same("boot-1", failed.durable.adoptedBoot(), "and the boot is recorded, so that a later settling does not adopt");
        // The digest is not the value's.
        Rig other = new Rig();
        boot(other, "boot-1", VALUE);
        other.ports.bootResult = "applied:00000000";
        other.engine.onBoot();
        same(null, other.durable.goodBody(), "a digest that is not the value's is not adopted");
        // A record that cannot be read is not replaced by the boot's step: the helper turns the shape off, as before.
        Rig unreadable = new Rig();
        unreadable.apply(ISLAND);
        boot(unreadable, "boot-2", VALUE);
        unreadable.store.unreadable = true;
        unreadable.engine.onBoot();
        same(null, unreadable.durable.adoptedBoot(), "a record that cannot be read adopts nothing");
        check(!unreadable.ports.slots().enabled(A) && !unreadable.ports.slots().enabled(B), "and the shape is turned off, as for any doubt");
    }

    /** Adoption is once per boot: a settling that comes after a run's own changes never takes the boot's shape back. */
    private static void oncePerBoot() {
        Rig rig = new Rig();
        boot(rig, "boot-1", VALUE);
        rig.engine.onBoot();
        rig.send("a", ISLAND_RIGHT);
        same("applied", rig.state(), "a request changes the shape");
        // The helper's process dies and its replacement settles: the overlay manager's result of the boot still says applied.
        for (int i = 0; i < 3; i++) {
            rig.restart();
            rig.engine.run();
            rig.engine.wake();
            rig.engine.onBootCompleted();
        }
        same(B, rig.durable.goodSlot(), "the replacement keeps what the request put in force");
        same(Rig.canonical(ISLAND_RIGHT), rig.durable.goodBody(), "with its body");
        // The shape is rolled back in this boot to edges_a (which holds the boot's shape still), and the process is replaced again.
        rig.ports.clock += 6000;
        rig.ports.forcedMismatch = "x";
        rig.send("a", CORNERS);
        rig.ports.forcedMismatch = null;
        rig.mayBeQuarantined.add(Rig.canonical(CORNERS));
        same("error:verify", rig.state(), "a failed trial");
        same(B, rig.durable.goodSlot(), "rolls back to what was in force");
        rig.restart();
        rig.engine.onBootCompleted();
        same(B, rig.durable.goodSlot(), "and a replacement does not take the boot's shape again");
        // The next boot adopts the next boot's shape, which is another value.
        boot(rig, "boot-2", VALUE_RIGHT);
        rig.engine.onBoot();
        same(A, rig.durable.goodSlot(), "the next boot takes its own shape");
        same(Rig.canonical(ISLAND_RIGHT), rig.durable.goodBody(), "with its body");
        same("boot-2", rig.durable.adoptedBoot(), "and records it");
        rig.invariants("once per boot", true);
    }

    /** What the state file carries is readable by the helper of the release before: the key is the only addition. */
    private static void stateKeys() {
        Rig rig = new Rig();
        boot(rig, "boot-1", VALUE);
        rig.engine.onBoot();
        java.util.Set<String> keys = new java.util.TreeSet<>(rig.store.disk.keySet());
        check(keys.contains("adopted.boot"), "the key of the boot adopted is written");
        Rig earlier = new Rig();
        earlier.apply(ISLAND);
        java.util.Set<String> before = new java.util.TreeSet<>(earlier.store.disk.keySet());
        keys.removeAll(before);
        check(keys.isEmpty() || keys.equals(new java.util.TreeSet<>(java.util.Arrays.asList("adopted.boot"))),
                "a record of the shape adds no key but the boot's: " + keys);
    }

    public static void main(String[] args) {
        adopts();
        anotherShape();
        rollsBackToTheBootShape();
        noneAndInvalid();
        cutShortTrial();
        owedWork();
        notAdopted();
        oncePerBoot();
        stateKeys();
        System.out.println("checks: " + checks);
        System.out.println("PASS");
    }
}
