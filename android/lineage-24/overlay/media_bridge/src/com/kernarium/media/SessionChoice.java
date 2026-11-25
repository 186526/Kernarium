// SPDX-License-Identifier: Apache-2.0
package com.kernarium.media;

import java.util.List;

/**
 * Which of Android's media sessions the host is told about: the media key session, the one a
 * headset button would reach, which is normally the one that played last; when there is none, the
 * session that plays and changed most recently. iOS has one Now Playing slot and Android has one
 * media key session, so the two line up. A session whose package is not a valid package name is
 * never chosen.
 */
final class SessionChoice {
    private SessionChoice() {}

    /** One session as the platform lists it. */
    static final class Candidate {
        final Object handle;
        final String packageName;
        /** Whether it is the media key session. */
        final boolean mediaKey;
        final boolean playing;
        /** When its state last changed, on any clock that the tool uses for all of them. */
        final long changedAtMs;

        Candidate(Object handle, String packageName, boolean mediaKey, boolean playing, long changedAtMs) {
            this.handle = handle;
            this.packageName = packageName;
            this.mediaKey = mediaKey;
            this.playing = playing;
            this.changedAtMs = changedAtMs;
        }
    }

    /** The session to tell the host about, or null when no session qualifies. */
    static Candidate choose(List<Candidate> candidates) {
        Candidate key = null;
        Candidate recent = null;
        for (Candidate candidate : candidates) {
            if (!Protocol.isPackageName(candidate.packageName)) {
                continue;
            }
            if (candidate.mediaKey && (key == null || candidate.changedAtMs > key.changedAtMs)) {
                key = candidate;
            }
            if (candidate.playing && (recent == null || candidate.changedAtMs > recent.changedAtMs)) {
                recent = candidate;
            }
        }
        return key != null ? key : recent;
    }
}
