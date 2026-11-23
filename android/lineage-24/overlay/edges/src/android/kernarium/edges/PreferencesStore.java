// SPDX-License-Identifier: Apache-2.0
package android.kernarium.edges;

import android.content.SharedPreferences;

import java.util.Map;

/** {@link EdgesState.Store} over one preferences file; a commit is one editor commit, which says whether it was written. */
final class PreferencesStore implements EdgesState.Store {
    private final SharedPreferences preferences;

    PreferencesStore(SharedPreferences preferences) {
        this.preferences = preferences;
    }

    @Override
    public String get(String key) {
        return preferences.getString(key, null);
    }

    @Override
    public boolean commit(Map<String, String> updates) {
        SharedPreferences.Editor editor = preferences.edit();
        for (Map.Entry<String, String> update : updates.entrySet()) {
            if (update.getValue() == null) {
                editor.remove(update.getKey());
            } else {
                editor.putString(update.getKey(), update.getValue());
            }
        }
        return editor.commit();
    }
}
