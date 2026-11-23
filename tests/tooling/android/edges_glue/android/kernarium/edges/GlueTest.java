// SPDX-License-Identifier: GPL-2.0-or-later
package android.kernarium.edges;

import android.app.job.JobParameters;
import android.app.job.JobScheduler;
import android.content.Context;
import android.content.Intent;
import android.os.SystemProperties;
import android.os.UserHandle;
import android.provider.Settings;

import java.util.Arrays;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * The job and boot callbacks of the glue, run against stand-ins that record what they are asked: that the user guard
 * is at the callbacks themselves (review R11), that the successor watch is scheduled before the running job is released
 * and that a refusal is handled (R5), and that the boot receiver arms before it advertises readiness and reads the key
 * once afterwards (R5, review M2). What the platform does with them is the guest test's.
 */
public final class GlueTest {
    private static int checks;

    private static void check(boolean condition, String what) {
        checks++;
        if (!condition) {
            throw new AssertionError(what);
        }
    }

    private static void same(Object expected, Object actual, String what) {
        check(expected.equals(actual), what + ": expected <" + expected + "> but was <" + actual + ">");
    }

    private static final String BOOT_ANSWER = "answer v=1 n=boot g=- d=off s=off";
    private static StubScheduler scheduler;
    /** One store for the process's one engine, which keeps the store it was built over. */
    private static final MapPreferences PREFERENCES = new MapPreferences();

    private static void reset(int user) {
        Recorder.EVENTS.clear();
        SystemProperties.values.clear();
        UserHandle.user = user;
        Settings.Global.request = null;
        Settings.Global.boot = 1;
        scheduler = new StubScheduler();
        Context context = new Context();
        Context.application = context;
        PREFERENCES.values.clear();
        Context.preferences = PREFERENCES;
        Context.services.clear();
        Context.services.put(JobScheduler.class, scheduler);
        Context.services.put(android.content.om.OverlayManager.class, new android.content.om.OverlayManager());
    }

    /** Runs what is queued on the helper's worker, then returns: the worker takes its work in order. */
    private static void drain() throws InterruptedException {
        CountDownLatch done = new CountDownLatch(1);
        EdgesApplier.execute(done::countDown);
        check(done.await(20, TimeUnit.SECONDS), "the worker finished");
    }

    private static List<String> events() {
        return Arrays.asList(Recorder.EVENTS.toArray(new String[0]));
    }

    private static void guard() throws InterruptedException {
        reset(10);
        EdgesJobService service = new EdgesJobService();
        check(!service.onStartJob(new JobParameters(EdgesJobService.JOB_ID_A)), "a job that runs in another user starts nothing");
        drain();
        same(Arrays.asList(), events(), "and schedules nothing, finishes nothing, answers nothing");
        check(!EdgesJobService.schedule(Context.application, EdgesJobService.JOB_ID_A), "no job is armed there");
        check(!EdgesJobService.ensureArmed(Context.application), "nor at boot");
        Settings.Global.request = "v=1 n=0a0b0c0d g=1 m=c off";
        new BootReceiver().onReceive(Context.application, new Intent(Intent.ACTION_LOCKED_BOOT_COMPLETED));
        new BootReceiver().onReceive(Context.application, new Intent(Intent.ACTION_BOOT_COMPLETED));
        drain();
        same(Arrays.asList(), events(), "the boot receiver does nothing in another user");
        check(SystemProperties.values.isEmpty(), "and answers nothing");
    }

    private static void successor() throws InterruptedException {
        reset(0);
        EdgesJobService service = new EdgesJobService();
        check(service.onStartJob(new JobParameters(EdgesJobService.JOB_ID_A)), "a job in the system user runs");
        drain();
        same(Arrays.asList("schedule " + EdgesJobService.JOB_ID_B, "jobFinished " + EdgesJobService.JOB_ID_A + " false"), events(),
                "the next watch is scheduled before the running job is released");
        Recorder.EVENTS.clear();
        check(service.onStartJob(new JobParameters(EdgesJobService.JOB_ID_B)), "the next job runs");
        drain();
        same(Arrays.asList("schedule " + EdgesJobService.JOB_ID_A, "jobFinished " + EdgesJobService.JOB_ID_B + " false"), events(),
                "and hands the watch back to the first id");
        // A request in the key is answered between the two, after the watch was secured.
        Recorder.EVENTS.clear();
        Settings.Global.request = "v=1 n=0a0b0c0d g=1 m=c off";
        service.onStartJob(new JobParameters(EdgesJobService.JOB_ID_A));
        drain();
        same(Arrays.asList("schedule " + EdgesJobService.JOB_ID_B, "answer v=1 n=0a0b0c0d g=1 d=off s=pending",
                "answer v=1 n=0a0b0c0d g=1 d=off s=off", "jobFinished " + EdgesJobService.JOB_ID_A + " false"), events(),
                "the watch is secured first, then the request is answered, then the job is released");
    }

    private static void refusal() throws InterruptedException {
        reset(0);
        scheduler.refuse = true;
        EdgesJobService service = new EdgesJobService();
        check(service.onStartJob(new JobParameters(EdgesJobService.JOB_ID_A)), "the job runs");
        drain();
        List<String> events = events();
        same("jobFinished " + EdgesJobService.JOB_ID_A + " true", events.get(events.size() - 1),
                "a refused successor makes the job ask to be run again, which keeps the watch");
        same(3, events.size() - 1, "after three attempts");
        for (String event : events.subList(0, events.size() - 1)) {
            same("schedule " + EdgesJobService.JOB_ID_B, event, "each of them for the successor");
        }
    }

    private static void boot() throws InterruptedException {
        reset(0);
        Settings.Global.request = "v=1 n=0a0b0c0d g=1 m=c off";
        new BootReceiver().onReceive(Context.application, new Intent(Intent.ACTION_LOCKED_BOOT_COMPLETED));
        drain();
        same(Arrays.asList("schedule " + EdgesJobService.JOB_ID_A, BOOT_ANSWER, "answer v=1 n=0a0b0c0d g=1 d=off s=pending",
                "answer v=1 n=0a0b0c0d g=1 d=off s=off", "receiver finished"), events(),
                "the watch is armed, then n=boot is answered, then the key is read once");
        // The same request is not taken again by the next boot broadcast: it was answered.
        Recorder.EVENTS.clear();
        new BootReceiver().onReceive(Context.application, new Intent(Intent.ACTION_BOOT_COMPLETED));
        drain();
        same(Arrays.asList("receiver finished"), events(), "a watch that is armed is left alone, and an answered request costs nothing");
        // Nothing is advertised when no watch could be armed, and the key is not read.
        reset(0);
        scheduler.refuse = true;
        Settings.Global.request = "v=1 n=0a0b0c0d g=1 m=c off";
        new BootReceiver().onReceive(Context.application, new Intent(Intent.ACTION_LOCKED_BOOT_COMPLETED));
        drain();
        check(!events().contains(BOOT_ANSWER) && SystemProperties.values.isEmpty(), "no readiness is advertised without a watch: " + events());
        same("receiver finished", events().get(events().size() - 1), "the receiver is released");
        // A watch that runs is not replaced.
        reset(0);
        scheduler.pending.add(EdgesJobService.JOB_ID_B);
        new BootReceiver().onReceive(Context.application, new Intent(Intent.ACTION_LOCKED_BOOT_COMPLETED));
        drain();
        check(!events().contains("schedule " + EdgesJobService.JOB_ID_A) && events().contains(BOOT_ANSWER),
                "a watch that is already scheduled or running is not scheduled over: " + events());
    }

    public static void main(String[] args) throws InterruptedException {
        guard();
        successor();
        refusal();
        boot();
        System.out.println(checks + " checks");
        System.out.println("PASS");
    }
}
