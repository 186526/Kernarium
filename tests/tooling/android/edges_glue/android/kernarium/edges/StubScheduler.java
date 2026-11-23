// SPDX-License-Identifier: GPL-2.0-or-later
package android.kernarium.edges;

import android.app.job.JobInfo;
import android.app.job.JobScheduler;

import java.util.HashSet;
import java.util.Set;

/** A job scheduler that records what it is asked, accepts or refuses, and keeps the jobs it accepted. */
final class StubScheduler extends JobScheduler {
    boolean refuse;
    final Set<Integer> pending = new HashSet<>();

    @Override
    public int schedule(JobInfo job) {
        Recorder.add("schedule " + job.getId());
        if (refuse) {
            return 0;
        }
        pending.add(job.getId());
        return RESULT_SUCCESS;
    }

    @Override
    public JobInfo getPendingJob(int id) {
        return pending.contains(id) ? new JobInfo.Builder(id, null).build() : null;
    }
}
