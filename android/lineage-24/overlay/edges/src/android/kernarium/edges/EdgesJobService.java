// SPDX-License-Identifier: Apache-2.0
package android.kernarium.edges;

import android.app.job.JobInfo;
import android.app.job.JobParameters;
import android.app.job.JobScheduler;
import android.app.job.JobService;
import android.content.ComponentName;
import android.content.Context;
import android.provider.Settings;
import android.util.Log;

/**
 * Takes the host's request: a job that a change of the setting triggers, half a second after the change and a second at
 * most. A content-trigger job fires once, so each run arms it again, and the boot receiver arms it at every boot (the
 * system refuses to persist a job with a content trigger).
 */
public final class EdgesJobService extends JobService {
    static final int JOB_ID = 7301;
    /** The least delays the job scheduler allows for a content trigger. */
    private static final long UPDATE_DELAY_MILLIS = 500;
    private static final long MAXIMUM_DELAY_MILLIS = 1000;

    /** Schedules the job, which replaces one of the same id. Only the system user's process calls it. */
    static void arm(Context context) {
        JobScheduler scheduler = context.getSystemService(JobScheduler.class);
        JobInfo job = new JobInfo.Builder(JOB_ID, new ComponentName(context, EdgesJobService.class))
                .addTriggerContentUri(new JobInfo.TriggerContentUri(Settings.Global.getUriFor(EdgesApplier.KEY), 0))
                .setTriggerContentUpdateDelay(UPDATE_DELAY_MILLIS)
                .setTriggerContentMaxDelay(MAXIMUM_DELAY_MILLIS)
                .setPersisted(false)
                .build();
        if (scheduler.schedule(job) != JobScheduler.RESULT_SUCCESS) {
            Log.e(EdgesApplier.TAG, "the job was not scheduled");
        }
    }

    @Override
    public boolean onStartJob(JobParameters params) {
        final Context context = getApplicationContext();
        EdgesApplier.execute(() -> {
            try {
                EdgesApplier.engine(context).run();
            } catch (RuntimeException e) {
                Log.e(EdgesApplier.TAG, "a request failed", e);
            } finally {
                jobFinished(params, false);
                arm(context);
            }
            // The trigger sees only the changes after it was armed: a request written between the last read and the
            // arming is taken here. A request that was answered costs a read and writes nothing.
            try {
                EdgesApplier.engine(context).run();
            } catch (RuntimeException e) {
                Log.e(EdgesApplier.TAG, "a request failed", e);
            }
        });
        return true;
    }

    @Override
    public boolean onStopJob(JobParameters params) {
        // The run goes on to its end and arms the job again; a job that was replaced by its own re-arm lands here.
        return false;
    }
}
