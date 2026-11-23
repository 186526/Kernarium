// SPDX-License-Identifier: Apache-2.0
package android.kernarium.edges;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.UserHandle;
import android.util.Log;

/**
 * At each boot: arms the job, restores from a trial that a crash left, and answers {@code n=boot}. It never commits a
 * request; the host sends its own. Outside the system user it does nothing, and so does the engine.
 */
public final class BootReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        if (UserHandle.myUserId() != UserHandle.USER_SYSTEM || intent == null) {
            return;
        }
        final String action = intent.getAction();
        final Context application = context.getApplicationContext() != null ? context.getApplicationContext() : context;
        final PendingResult result = goAsync();
        EdgesApplier.execute(() -> {
            try {
                EdgesEngine engine = EdgesApplier.engine(application);
                if (Intent.ACTION_LOCKED_BOOT_COMPLETED.equals(action)) {
                    engine.onBoot();
                } else if (Intent.ACTION_BOOT_COMPLETED.equals(action)) {
                    engine.onBootCompleted();
                }
            } catch (RuntimeException e) {
                Log.e(EdgesApplier.TAG, "boot handling failed", e);
            } finally {
                try {
                    EdgesJobService.arm(application);
                } finally {
                    result.finish();
                }
            }
        });
    }
}
