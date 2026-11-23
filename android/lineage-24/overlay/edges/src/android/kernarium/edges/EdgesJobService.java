// SPDX-License-Identifier: Apache-2.0
package android.kernarium.edges;

import android.app.job.JobInfo;
import android.app.job.JobParameters;
import android.app.job.JobScheduler;
import android.app.job.JobService;
import android.content.ComponentName;
import android.content.Context;
import android.os.UserHandle;
import android.provider.Settings;
import android.util.Log;

/**
 * Takes the host's request: a job that a change of the setting triggers, half a second after the change and a second at
 * most. A content-trigger job fires once, so the job that runs hands the watch to a successor under the other of two
 * ids before it reads the key and before it is released, and the boot receiver arms the first one at every boot (the
 * system refuses to persist a job with a content trigger). A change before the successor was armed is in the key when
 * the run reads it, and one after it fires the successor, so no change falls between.
 *
 * <p>Work the helper owes, a rollback or an off that the ledger holds back until the oldest change leaves its window,
 * is not waiting for a request: after each run the helper asks the engine how long it is until that work may go, and a
 * timer job (again under one of two alternating ids) wakes it then, and again for as long as something is owed.
 */
public final class EdgesJobService extends JobService {
    /** The two ids take turns, so that arming the next job never stops the one that runs. */
    static final int JOB_ID_A = 7301;
    static final int JOB_ID_B = 7302;
    /** The timer jobs that wake the helper for work it owes, which take turns in the same way. */
    static final int WAKE_ID_A = 7303;
    static final int WAKE_ID_B = 7304;
    /** The least delays the job scheduler allows for a content trigger. */
    private static final long UPDATE_DELAY_MILLIS = 500;
    private static final long MAXIMUM_DELAY_MILLIS = 1000;
    private static final int SCHEDULE_ATTEMPTS = 3;
    private static final long SCHEDULE_RETRY_MILLIS = 200;
    /** A wake-up is not asked for sooner than this, and may come this much later than asked. */
    private static final long WAKE_MINIMUM_MILLIS = 1000;
    private static final long WAKE_SLACK_MILLIS = 1000;

    /** The jobs that run, by id, and whether each has secured its successor: a job stopped before that asks to run again. */
    private static final java.util.concurrent.ConcurrentHashMap<Integer, Boolean> SECURED = new java.util.concurrent.ConcurrentHashMap<>();

    /** The wake-up job that runs, or 0: the next one is armed under the other id, which never stops it. */
    private static volatile int runningWake;

    static int successor(int id) {
        return id == JOB_ID_A ? JOB_ID_B : JOB_ID_A;
    }

    static boolean isWake(int id) {
        return id == WAKE_ID_A || id == WAKE_ID_B;
    }

    /** Whether this process is the system user's, the only one that arms the job or runs it. */
    static boolean inSystemUser() {
        return UserHandle.myUserId() == UserHandle.USER_SYSTEM;
    }

    /** Schedules the job under the id, trying a few times; true when the job scheduler accepted it. */
    static boolean schedule(Context context, int id) {
        if (!inSystemUser()) {
            return false;
        }
        JobInfo job = new JobInfo.Builder(id, new ComponentName(context, EdgesJobService.class))
                .addTriggerContentUri(new JobInfo.TriggerContentUri(Settings.Global.getUriFor(EdgesApplier.KEY), 0))
                .setTriggerContentUpdateDelay(UPDATE_DELAY_MILLIS)
                .setTriggerContentMaxDelay(MAXIMUM_DELAY_MILLIS)
                .setPersisted(false)
                .build();
        return submit(context.getSystemService(JobScheduler.class), job);
    }

    private static boolean submit(JobScheduler scheduler, JobInfo job) {
        final int id = job.getId();
        for (int attempt = 0; attempt < SCHEDULE_ATTEMPTS; attempt++) {
            if (scheduler.schedule(job) == JobScheduler.RESULT_SUCCESS) {
                return true;
            }
            Log.e(EdgesApplier.TAG, "the job " + id + " was not scheduled");
            if (attempt + 1 < SCHEDULE_ATTEMPTS) {
                try {
                    Thread.sleep(SCHEDULE_RETRY_MILLIS);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    break;
                }
            }
        }
        return false;
    }

    /**
     * Arms the timer that wakes the helper for the work it owes: when the engine says how long it is until that work may
     * go, a job is scheduled for then, under the id the running wake-up does not hold. True when nothing is owed or the
     * job scheduler accepted the job.
     */
    static boolean armWake(Context context, EdgesEngine engine) {
        if (!inSystemUser()) {
            return false;
        }
        long delay = engine.retryDelayMillis();
        if (delay < 0) {
            return true;
        }
        delay = Math.max(delay, WAKE_MINIMUM_MILLIS);
        int id = runningWake == WAKE_ID_A ? WAKE_ID_B : WAKE_ID_A;
        JobInfo job = new JobInfo.Builder(id, new ComponentName(context, EdgesJobService.class))
                .setMinimumLatency(delay)
                .setOverrideDeadline(delay + WAKE_SLACK_MILLIS)
                .setPersisted(false)
                .build();
        return submit(context.getSystemService(JobScheduler.class), job);
    }

    /**
     * Makes sure a watch exists: leaves a job that is scheduled or running alone, because arming over one that runs
     * would stop it, and schedules the first id otherwise. True when a watch exists afterwards.
     */
    static boolean ensureArmed(Context context) {
        if (!inSystemUser()) {
            return false;
        }
        JobScheduler scheduler = context.getSystemService(JobScheduler.class);
        if (scheduler.getPendingJob(JOB_ID_A) != null || scheduler.getPendingJob(JOB_ID_B) != null) {
            return true;
        }
        return schedule(context, JOB_ID_A);
    }

    @Override
    public boolean onStartJob(JobParameters params) {
        if (!inSystemUser()) {
            // The job is armed only in the system user; one that runs elsewhere does nothing and is not re-armed.
            return false;
        }
        final Context context = getApplicationContext();
        final int id = params.getJobId();
        if (isWake(id)) {
            runningWake = id;
            EdgesApplier.execute(() -> {
                boolean again = true;
                try {
                    EdgesEngine engine = EdgesApplier.engine(context);
                    engine.wake();
                    again = !armWake(context, engine);
                } catch (RuntimeException e) {
                    Log.e(EdgesApplier.TAG, "a wake-up failed", e);
                } finally {
                    runningWake = 0;
                    jobFinished(params, again);
                }
            });
            return true;
        }
        SECURED.put(id, false);
        EdgesApplier.execute(() -> {
            // The watch goes first: when the scheduler refuses it, the job asks to be run again as it is, which keeps
            // the trigger, rather than letting the watch end.
            boolean secured = schedule(context, successor(id));
            SECURED.put(id, secured);
            try {
                EdgesEngine engine = EdgesApplier.engine(context);
                engine.run();
                if (!armWake(context, engine)) {
                    Log.e(EdgesApplier.TAG, "the wake-up for what is owed was not scheduled");
                }
            } catch (RuntimeException e) {
                Log.e(EdgesApplier.TAG, "a request failed", e);
            } finally {
                SECURED.remove(id);
                jobFinished(params, !secured);
            }
        });
        return true;
    }

    @Override
    public boolean onStopJob(JobParameters params) {
        if (isWake(params.getJobId())) {
            // A wake-up that was stopped did not settle what was owed: it is run again.
            return true;
        }
        // A job that is stopped while its successor is not secured would end the watch: it asks to run again, which
        // keeps the trigger. Once the successor has the watch the run goes on to its end and there is nothing to ask for.
        Boolean secured = SECURED.get(params.getJobId());
        return secured != null && !secured;
    }
}
