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
 */
public final class EdgesJobService extends JobService {
    /** The two ids take turns, so that arming the next job never stops the one that runs. */
    static final int JOB_ID_A = 7301;
    static final int JOB_ID_B = 7302;
    /** The least delays the job scheduler allows for a content trigger. */
    private static final long UPDATE_DELAY_MILLIS = 500;
    private static final long MAXIMUM_DELAY_MILLIS = 1000;
    private static final int SCHEDULE_ATTEMPTS = 3;
    private static final long SCHEDULE_RETRY_MILLIS = 200;

    /** The jobs that run, by id, and whether each has secured its successor: a job stopped before that asks to run again. */
    private static final java.util.concurrent.ConcurrentHashMap<Integer, Boolean> SECURED = new java.util.concurrent.ConcurrentHashMap<>();

    static int successor(int id) {
        return id == JOB_ID_A ? JOB_ID_B : JOB_ID_A;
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
        JobScheduler scheduler = context.getSystemService(JobScheduler.class);
        JobInfo job = new JobInfo.Builder(id, new ComponentName(context, EdgesJobService.class))
                .addTriggerContentUri(new JobInfo.TriggerContentUri(Settings.Global.getUriFor(EdgesApplier.KEY), 0))
                .setTriggerContentUpdateDelay(UPDATE_DELAY_MILLIS)
                .setTriggerContentMaxDelay(MAXIMUM_DELAY_MILLIS)
                .setPersisted(false)
                .build();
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
        SECURED.put(id, false);
        EdgesApplier.execute(() -> {
            // The watch goes first: when the scheduler refuses it, the job asks to be run again as it is, which keeps
            // the trigger, rather than letting the watch end.
            boolean secured = schedule(context, successor(id));
            SECURED.put(id, secured);
            try {
                EdgesApplier.engine(context).run();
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
        // A job that is stopped while its successor is not secured would end the watch: it asks to run again, which
        // keeps the trigger. Once the successor has the watch the run goes on to its end and there is nothing to ask for.
        Boolean secured = SECURED.get(params.getJobId());
        return secured != null && !secured;
    }
}
