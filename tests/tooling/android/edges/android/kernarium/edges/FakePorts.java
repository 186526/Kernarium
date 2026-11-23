// SPDX-License-Identifier: GPL-2.0-or-later
package android.kernarium.edges;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * A fake platform for the helper's logic: an overlay manager that keeps the slots and refuses what the real one
 * refuses (a disable of a slot that does not exist), a display that shows the shape of the enabled slot as the
 * framework would, a property, a setting, a clock that only moves when the logic sleeps, and hooks that stop the
 * logic where a killed process would stop.
 */
final class FakePorts implements EdgesPorts {
    /** A process that was killed: not a RuntimeException, so that nothing in the logic catches it. */
    static final class Crash extends Error {
        private static final long serialVersionUID = 1L;
    }

    /** What changes what the display shows, for a test that needs a display that disagrees. */
    interface Perturb {
        void apply(EdgesVerifier.Observed observed);
    }

    /** A slot as the overlay manager keeps it. */
    static final class FakeSlot {
        EdgesShape.Shape shape;
        boolean enabled;
    }

    String request;
    String answer = "";
    int user;
    long clock = 100000;
    String boot = "boot-1";
    String fingerprint = "fingerprint-1";
    EdgesShape.Display display = new EdgesShape.Display(804, 1748, 320);
    int rotation;
    final Map<String, FakeSlot> slots = new HashMap<>();
    /** Everything the logic did to the platform, in order. */
    final List<String> log = new ArrayList<>();
    /** The clock at each commit that went through. */
    final List<Long> commitTimes = new ArrayList<>();
    /** The writes of the answer property. */
    final List<String> answers = new ArrayList<>();
    Perturb perturb;
    /** Throw {@link Crash} after the Nth event whose log entry starts with this (1 = the first); null for never. */
    String crashAfter;
    int crashOccurrence = 1;
    private int crashSeen;
    /** The commits that fail with an exception, by the number of the commit counting from 1; 0 for none. */
    int failCommitNumber;
    private int commits;
    /** Every verification that was begun must be closed. */
    int verificationsBegun;
    int verificationsClosed;
    /** Called at each sleep with the clock after it. */
    Runnable onSleep;
    /** The verification's mismatch, instead of what the display shows, for the next verifications. */
    String forcedMismatch;
    /** Called as a verification or a check starts to read the display: a mode change that lands during it. */
    Runnable onRead;

    FakePorts() {
        this.slots.clear();
    }

    private void event(String entry) {
        log.add(entry);
        if (crashAfter != null && entry.startsWith(crashAfter) && ++crashSeen == crashOccurrence) {
            throw new Crash();
        }
    }

    int count(String prefix) {
        int n = 0;
        for (String entry : log) {
            if (entry.startsWith(prefix)) {
                n++;
            }
        }
        return n;
    }

    /** The slot that is enabled, or null. */
    String enabledSlot() {
        for (Map.Entry<String, FakeSlot> entry : slots.entrySet()) {
            if (entry.getValue().enabled) {
                return entry.getKey();
            }
        }
        return null;
    }

    /**
     * What the framework does when the display's mode changes under an overlay: the string is anchored, so the pieces
     * keep their place relative to the centre and the bottom, and the shape follows the new size. Centred pieces only.
     */
    private static EdgesShape.Shape reshaped(EdgesShape.Shape shape, EdgesShape.Display mode) {
        if (shape.width == mode.width && shape.height == mode.height) {
            return shape;
        }
        int dx = Math.floorDiv(mode.width - shape.width, 2);
        int[] top = shape.top == null ? null : new int[] {shape.top[0] + dx, shape.top[1], shape.top[2] + dx, shape.top[3]};
        int[] bottom = shape.bottom == null ? null : new int[] {shape.bottom[0] + dx,
            mode.height - (shape.height - shape.bottom[1]), shape.bottom[2] + dx, mode.height};
        return new EdgesShape.Shape(shape.cutout, shape.radiusTop, shape.radiusBottom, shape.padding, top, bottom,
                shape.bodyRadiusTop, shape.bodyRadiusBottom, shape.bodyPadding, mode.width, mode.height);
    }

    EdgesVerifier.Observed observe() {
        if (onRead != null) {
            Runnable once = onRead;
            onRead = null;
            once.run();
        }
        EdgesVerifier.Observed out;
        FakeSlot enabled = null;
        for (FakeSlot slot : slots.values()) {
            if (slot.enabled) {
                enabled = slot;
            }
        }
        if (enabled == null) {
            out = new EdgesVerifier.Observed();
            out.rotation = rotation;
            boolean flipped = (rotation & 1) != 0;
            out.width = flipped ? display.height : display.width;
            out.height = flipped ? display.width : display.height;
            for (int corner = 0; corner < 4; corner++) {
                out.center[corner] = new int[] {0, 0};
            }
        } else {
            out = EdgesVerifier.expected(reshaped(enabled.shape, display), rotation);
        }
        out.densityDpi = display.densityDpi;
        out.maxWidth = display.maxWidth;
        out.maxHeight = display.maxHeight;
        if (perturb != null) {
            perturb.apply(out);
        }
        return out;
    }

    @Override
    public String readRequest() {
        return request;
    }

    @Override
    public String readAnswer() {
        return answer;
    }

    @Override
    public void writeAnswer(String line) {
        answer = line;
        answers.add(line);
        event("answer " + line);
    }

    @Override
    public int userId() {
        return user;
    }

    @Override
    public long elapsedRealtime() {
        return clock;
    }

    @Override
    public void sleep(long millis) {
        clock += millis;
        log.add("sleep " + millis);
        if (onSleep != null) {
            onSleep.run();
        }
    }

    @Override
    public String bootToken() {
        return boot;
    }

    @Override
    public String fingerprint() {
        return fingerprint;
    }

    @Override
    public EdgesShape.Display display() {
        return display;
    }

    @Override
    public Slots slots() {
        FakeSlot a = slots.get(EdgesEngine.SLOT_A);
        FakeSlot b = slots.get(EdgesEngine.SLOT_B);
        return new Slots(a != null, a != null && a.enabled, b != null, b != null && b.enabled);
    }

    @Override
    public void unregister(String slot) throws EdgesException {
        if (slots.remove(slot) == null) {
            throw new EdgesException("no such slot " + slot);
        }
        event("unregister " + slot);
    }

    @Override
    public void register(String slot, EdgesShape.Shape shape) throws EdgesException {
        if (slots.containsKey(slot)) {
            throw new EdgesException("slot " + slot + " exists");
        }
        FakeSlot created = new FakeSlot();
        created.shape = shape;
        slots.put(slot, created);
        event("register " + slot);
    }

    @Override
    public Verification beginVerification() {
        log.add("begin-verification");
        verificationsBegun++;
        return new Verification() {
            @Override
            public EdgesVerifier.Result await(EdgesVerifier.Target target, long timeoutMillis) {
                log.add("await " + timeoutMillis);
                return judge(target, timeoutMillis);
            }

            @Override
            public void close() {
                verificationsClosed++;
            }
        };
    }

    @Override
    public void commit(String enable, String disable) throws EdgesException {
        commits++;
        if (commits == failCommitNumber) {
            throw new EdgesException("commit refused");
        }
        // The real overlay manager refuses the whole transaction for a name it does not know.
        if ((enable != null && !slots.containsKey(enable)) || (disable != null && !slots.containsKey(disable))) {
            throw new EdgesException("unknown overlay in " + enable + "/" + disable);
        }
        if (enable != null) {
            slots.get(enable).enabled = true;
        }
        if (disable != null) {
            slots.get(disable).enabled = false;
        }
        commitTimes.add(clock);
        event("commit +" + enable + " -" + disable);
    }

    /** The clock advances by this between the polls of a verification that does not end at the first. */
    static final long POLL_MILLIS = 100;
    /** Called between two polls of a verification: where a test lets the display change while it is waited for. */
    Runnable onPoll;

    private EdgesVerifier.Result judge(EdgesVerifier.Target target, long timeoutMillis) {
        if (forcedMismatch != null) {
            return EdgesVerifier.Result.failed(forcedMismatch);
        }
        EdgesVerifier.Tracker tracker = new EdgesVerifier.Tracker(target);
        final long deadline = clock + timeoutMillis;
        while (true) {
            EdgesVerifier.Result result = tracker.step(this::observe, clock);
            if (result == null && clock >= deadline) {
                result = tracker.onTimeout(clock);
            }
            if (result != null) {
                return result;
            }
            clock += POLL_MILLIS;
            if (onPoll != null) {
                onPoll.run();
            }
        }
    }

    @Override
    public EdgesVerifier.Result check(EdgesVerifier.Target target, long timeoutMillis) {
        log.add("check");
        return judge(target, timeoutMillis);
    }
}
