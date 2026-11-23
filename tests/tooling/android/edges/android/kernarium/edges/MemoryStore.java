// SPDX-License-Identifier: GPL-2.0-or-later
package android.kernarium.edges;

import java.util.HashMap;
import java.util.Map;

/** Durable storage that survives a "killed" process: the test keeps it and builds a new engine over it. */
final class MemoryStore implements EdgesState.Store {
    final Map<String, String> values = new HashMap<>();
    /** The number of writes so far. */
    int commits;
    /** Throw {@link FakePorts.Crash} after this write has reached the store (1 = the first); 0 for never. */
    int crashAfterCommit;
    /** Make writes fail (return false) from this one on; 0 for never. */
    int failFromCommit;
    /** Make the writes that set this key fail (return false), whichever the number of the write; null for none. */
    String failWhenKey;

    @Override
    public String get(String key) {
        return values.get(key);
    }

    @Override
    public boolean commit(Map<String, String> updates) {
        commits++;
        if (failFromCommit != 0 && commits >= failFromCommit) {
            return false;
        }
        if (failWhenKey != null && updates.containsKey(failWhenKey)) {
            return false;
        }
        for (Map.Entry<String, String> entry : updates.entrySet()) {
            if (entry.getValue() == null) {
                values.remove(entry.getKey());
            } else {
                values.put(entry.getKey(), entry.getValue());
            }
        }
        if (crashAfterCommit != 0 && commits == crashAfterCommit) {
            throw new FakePorts.Crash();
        }
        return true;
    }
}
