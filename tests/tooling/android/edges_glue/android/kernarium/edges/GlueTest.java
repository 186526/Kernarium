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

    /**
     * Each scenario starts as a new process: the engine the glue keeps is dropped, and the helper's files directory
     * is a new, empty one.
     */
    private static void reset(int user) throws java.io.IOException {
        try {
            java.lang.reflect.Field engine = EdgesApplier.class.getDeclaredField("engine");
            engine.setAccessible(true);
            engine.set(null, null);
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
        Recorder.EVENTS.clear();
        SystemProperties.values.clear();
        UserHandle.user = user;
        Settings.Global.request = null;
        Settings.Global.onRead = null;
        Settings.Global.boot = 1;
        scheduler = new StubScheduler();
        Context context = new Context();
        Context.application = context;
        Context.filesDir = java.nio.file.Files.createTempDirectory("uml-edges-glue-").toFile();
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

    private static void guard() throws InterruptedException, java.io.IOException {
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

    private static void successor() throws InterruptedException, java.io.IOException {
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

    private static void refusal() throws InterruptedException, java.io.IOException {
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

    /** Review R5 (second round): a job the platform stops before its successor is secured asks to run again. */
    private static void stop() throws InterruptedException, java.io.IOException {
        reset(0);
        scheduler.refuse = true;
        EdgesJobService service = new EdgesJobService();
        JobParameters params = new JobParameters(EdgesJobService.JOB_ID_A);
        boolean[] asked = new boolean[1];
        scheduler.onSchedule = () -> asked[0] = service.onStopJob(params);
        check(service.onStartJob(params), "the job runs");
        drain();
        check(asked[0], "stopped while its successor is being scheduled, the job asks to run again");
        // After a refusal that ends the retries the job is released with the same request, and is no longer tracked.
        check(!service.onStopJob(params), "a job that finished is not asked to run again");
        // The successor is secured: the run goes on to its end and a stop asks for nothing.
        reset(0);
        EdgesJobService other = new EdgesJobService();
        JobParameters running = new JobParameters(EdgesJobService.JOB_ID_B);
        boolean[] stopped = {true};
        Settings.Global.request = "v=1 n=0a0b0c0d g=1 m=c off";
        Settings.Global.onRead = () -> stopped[0] = other.onStopJob(running);
        check(other.onStartJob(running), "the next job runs");
        drain();
        check(!stopped[0], "stopped while it runs with its successor secured, the job asks for nothing");
        check(!other.onStopJob(new JobParameters(EdgesJobService.JOB_ID_A)), "a stop of a job that never started asks for nothing");
    }

    private static void boot() throws InterruptedException, java.io.IOException {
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

    public static void main(String[] args) throws InterruptedException, java.io.IOException {
        guard();
        successor();
        refusal();
        stop();
        boot();
        System.out.println(checks + " checks");
        System.out.println("PASS");
    }
}
