// SPDX-License-Identifier: GPL-2.0-or-later
package android.kernarium.edges;

import android.content.SharedPreferences;

import java.util.HashMap;
import java.util.Map;

/** Preferences in memory: a commit is all or nothing and always reaches "storage". */
final class MapPreferences implements SharedPreferences {
    final Map<String, String> values = new HashMap<>();

    @Override
    public String getString(String key, String otherwise) {
        String value = values.get(key);
        return value == null ? otherwise : value;
    }

    @Override
    public Editor edit() {
        final Map<String, String> pending = new HashMap<>();
        final java.util.Set<String> removed = new java.util.HashSet<>();
        return new Editor() {
            @Override
            public Editor putString(String key, String value) {
                pending.put(key, value);
                removed.remove(key);
                return this;
            }

            @Override
            public Editor remove(String key) {
                pending.remove(key);
                removed.add(key);
                return this;
            }

            @Override
            public boolean commit() {
                values.putAll(pending);
                for (String key : removed) {
                    values.remove(key);
                }
                return true;
            }
        };
    }
}
