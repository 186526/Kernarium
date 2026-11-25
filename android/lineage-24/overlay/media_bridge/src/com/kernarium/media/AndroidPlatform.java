// SPDX-License-Identifier: Apache-2.0
package com.kernarium.media;

import android.content.Context;
import android.content.ContextWrapper;
import android.graphics.Bitmap;
import android.media.AudioAttributes;
import android.media.MediaFrameworkPlatformInitializer;
import android.media.MediaMetadata;
import android.media.MediaServiceManager;
import android.media.session.MediaController;
import android.media.session.MediaSession;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.Iterator;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.Executor;
import java.util.function.Supplier;

/**
 * {@link Bridge.Platform} on Android, for a process that runs as the adb shell user: the media
 * session manager and a controller per session, with the permission the shell user holds
 * ({@code MEDIA_CONTENT_CONTROL}, which the session service checks by the caller's uid). Nothing
 * here opens a file or a socket, writes a setting or a property, or holds a wake lock; the only
 * way out is the binder calls of the session service and of the sessions themselves.
 *
 * <p>Every change of a session reaches the tool as a callback (the list of sessions, the media key
 * session, and a session's state, metadata, audio info and end), and a session is watched before it
 * is first read, so the tool needs no timer of its own.
 */
final class AndroidPlatform implements Bridge.Platform {
    /** The package that owns the shell user's uid: the name the session service sees for a caller. */
    private static final String SHELL_PACKAGE = "com.android.shell";
    private static final String[] ARTWORK_KEYS = {
        MediaMetadata.METADATA_KEY_ALBUM_ART,
        MediaMetadata.METADATA_KEY_ART,
        MediaMetadata.METADATA_KEY_DISPLAY_ICON,
    };

    /** A session that is being watched, and when its state last changed. */
    private static final class Watched {
        final MediaController controller;
        MediaController.Callback callback;
        int state = -1;
        /** Whether the last read of the session found a state: one that did and then does not, has ended. */
        boolean hadState;
        /**
         * Whether the state that the session last sent says its position is unknown. The platform's own read projects
         * the position of a playing session from the time of its update, and so turns an unknown position into a
         * number that grows; the state that a callback carries is the session's own.
         */
        boolean unknownPosition;
        long changedAtMs;

        Watched(MediaController controller) {
            this.controller = controller;
        }

        /** Notes the state of the session at {@code now}; the time moves only when the state does. */
        void observe(int code, long now) {
            if (code != state) {
                state = code;
                changedAtMs = now;
            }
        }
    }

    /**
     * The context the session classes ask for. They read the caller's package name (the session
     * service lets the shell uid use any name, and this is its own) and, in the manager's
     * constructor only, the communication service, which only creating a session uses.
     */
    private static final class ShellContext extends ContextWrapper {
        ShellContext() {
            super(null);
        }

        @Override
        public Object getSystemService(String name) {
            return null;
        }

        @Override
        public String getPackageName() {
            return SHELL_PACKAGE;
        }

        @Override
        public String getOpPackageName() {
            return SHELL_PACKAGE;
        }
    }

    private final Wake wake;
    private final MediaSessionManager manager;
    private final Handler handler;
    private final Executor executor;
    private final Map<MediaSession.Token, Watched> watched = new HashMap<>();

    AndroidPlatform(Wake wake) throws Exception {
        this.wake = wake;
        // The manager takes the session service from this initializer, which a zygote child gets from
        // ActivityThread and a tool that app_process starts does not get from anywhere. Once per process.
        MediaFrameworkPlatformInitializer.setMediaServiceManager(new MediaServiceManager());
        HandlerThread thread = new HandlerThread("kernarium_media");
        thread.setDaemon(true);
        thread.start();
        handler = new Handler(thread.getLooper());
        executor = handler::post;
        manager = new MediaSessionManager(new ShellContext());
        manager.addOnActiveSessionsChangedListener(controllers -> wake.poke(), null, handler);
        manager.addOnMediaKeyEventSessionChangedListener(executor, (packageName, token) -> wake.poke());
    }

    @Override
    public synchronized Snapshot read() throws Exception {
        List<MediaController> controllers = manager.getActiveSessions(null);
        MediaSession.Token key = manager.getMediaKeyEventSession();
        long now = SystemClock.uptimeMillis();
        List<SessionChoice.Candidate> candidates = new ArrayList<>();
        Map<MediaSession.Token, Boolean> present = new HashMap<>();
        for (MediaController controller : controllers) {
            // A session is an application's, and so is everything it hands over: one that cannot be read is
            // skipped, as if it were not there, and is no failure of the platform.
            try {
                MediaSession.Token token = controller.getSessionToken();
                present.put(token, Boolean.TRUE);
                Watched entry = watched.get(token);
                if (entry == null) {
                    entry = watch(controller, token, now);
                }
                PlaybackState state = controller.getPlaybackState();
                int code = state == null ? 0 : state.getState();
                entry.hadState = state != null;
                entry.observe(code, now);
                candidates.add(new SessionChoice.Candidate(entry, controller.getPackageName(), token.equals(key),
                        Snapshot.isPlayingState(code), entry.changedAtMs));
            } catch (RuntimeException problem) {
                continue;
            }
        }
        for (Iterator<Map.Entry<MediaSession.Token, Watched>> it = watched.entrySet().iterator(); it.hasNext();) {
            Map.Entry<MediaSession.Token, Watched> gone = it.next();
            if (!present.containsKey(gone.getKey())) {
                gone.getValue().controller.unregisterCallback(gone.getValue().callback);
                it.remove();
            }
        }
        while (true) {
            SessionChoice.Candidate chosen = SessionChoice.choose(candidates);
            if (chosen == null) {
                return null;
            }
            try {
                return snapshot((Watched) chosen.handle, chosen.packageName);
            } catch (RuntimeException problem) {
                candidates.remove(chosen);
            }
        }
    }

    private Watched watch(MediaController controller, MediaSession.Token token, long now) {
        Watched entry = new Watched(controller);
        entry.changedAtMs = now;
        entry.callback = new MediaController.Callback() {
            @Override
            public void onPlaybackStateChanged(PlaybackState state) {
                // The change is noted when the platform says it happened: a session that pauses and plays again
                // between two reads has changed, though a read finds it as it found it.
                long at = SystemClock.uptimeMillis();
                synchronized (AndroidPlatform.this) {
                    entry.observe(state == null ? 0 : state.getState(), at);
                    entry.unknownPosition = state != null && state.getPosition() < 0;
                }
                wake.poke();
            }

            @Override
            public void onMetadataChanged(MediaMetadata metadata) {
                wake.poke();
            }

            @Override
            public void onAudioInfoChanged(MediaController.PlaybackInfo info) {
                wake.poke();
            }

            @Override
            public void onSessionDestroyed() {
                wake.poke();
            }
        };
        controller.registerCallback(entry.callback, handler);
        watched.put(token, entry);
        return entry;
    }

    /**
     * What the session says now. Its state is read here once more, and a session that had one when it was chosen and
     * has none now has ended: it is not answered for (the caller throws it out and chooses again). Every other field
     * is the application's to get wrong, and one that cannot be read is absent.
     */
    private static Snapshot snapshot(Watched entry, String packageName) {
        MediaController controller = entry.controller;
        PlaybackState state = controller.getPlaybackState();
        if (state == null && entry.hadState) {
            throw new IllegalStateException("the session has ended");
        }
        MediaMetadata metadata = guarded(controller::getMetadata, null);
        MediaController.PlaybackInfo info = guarded(controller::getPlaybackInfo, null);
        int code = state == null ? 0 : state.getState();
        long duration = metadata == null ? -1 : guarded(() -> metadata.getLong(MediaMetadata.METADATA_KEY_DURATION), -1L);
        float speed = state == null ? 0f : state.getPlaybackSpeed();
        long position = state == null || entry.unknownPosition ? -1
                : Position.now(state.getPosition(), state.getLastPositionUpdateTime(), SystemClock.elapsedRealtime(),
                        speed, Snapshot.advancesState(code), duration);
        AudioAttributes attributes = info == null ? null : guarded(info::getAudioAttributes, null);
        String title = first(metadata, MediaMetadata.METADATA_KEY_TITLE, MediaMetadata.METADATA_KEY_DISPLAY_TITLE);
        String artist = first(metadata, MediaMetadata.METADATA_KEY_ARTIST, MediaMetadata.METADATA_KEY_ALBUM_ARTIST,
                MediaMetadata.METADATA_KEY_DISPLAY_SUBTITLE);
        String album = first(metadata, MediaMetadata.METADATA_KEY_ALBUM);
        return new Snapshot(packageName, code, position, speed, state == null ? 0 : state.getActions(),
                attributes == null ? 0 : guarded(attributes::getUsage, 0),
                attributes == null ? 0 : guarded(attributes::getContentType, 0),
                info == null ? 0 : guarded(info::getPlaybackType, 0), title, artist, album, duration,
                artworkOf(metadata, 31L * (31L * Objects.hashCode(title) + Objects.hashCode(artist)) + Objects.hashCode(album)),
                controller);
    }

    /** A read of something that an application supplied, or {@code absent} when the platform cannot hand it over. */
    private static <T> T guarded(Supplier<T> read, T absent) {
        try {
            return read.get();
        } catch (RuntimeException problem) {
            return absent;
        }
    }

    /** The first of the keys that has a text: a metadata field that an application left out is empty. */
    private static String first(MediaMetadata metadata, String... keys) {
        if (metadata != null) {
            for (String key : keys) {
                String text = guarded(() -> metadata.getString(key), null);
                if (text != null && !text.isEmpty()) {
                    return text;
                }
            }
        }
        return null;
    }

    /**
     * The key of the session's picture, or null when it has none. A new Bitmap comes with every read of the
     * metadata, so the key is made of what the picture holds (see {@link PictureKey}); one that cannot be
     * sampled is a key of its own, which the tool converts every time, as it must.
     */
    private static PictureKey artworkOf(MediaMetadata metadata, long text) {
        if (metadata != null) {
            for (String key : ARTWORK_KEYS) {
                Bitmap bitmap = guarded(() -> metadata.getBitmap(key), null);
                if (bitmap != null) {
                    return guarded(() -> keyOf(bitmap, text), null);
                }
            }
        }
        return null;
    }

    private static PictureKey keyOf(Bitmap bitmap, long text) {
        int width = bitmap.getWidth();
        int height = bitmap.getHeight();
        if (width <= 0 || height <= 0 || bitmap.getConfig() == Bitmap.Config.HARDWARE) {
            return PictureKey.unique(bitmap, width, height);
        }
        try {
            return PictureKey.of(bitmap, width, height, bitmap::getPixel, text);
        } catch (RuntimeException problem) {
            return PictureKey.unique(bitmap, width, height);
        }
    }

    @Override
    public PixelSource loadArtwork(Object key) {
        Bitmap bitmap = (Bitmap) ((PictureKey) key).handle;
        // A picture that sits in graphics memory has no pixels to read.
        if (bitmap.getConfig() == Bitmap.Config.HARDWARE) {
            return null;
        }
        return new PixelSource() {
            @Override
            public int width() {
                return bitmap.getWidth();
            }

            @Override
            public int height() {
                return bitmap.getHeight();
            }

            @Override
            public void readRow(int y, int[] argb) {
                bitmap.getPixels(argb, 0, bitmap.getWidth(), 0, y, bitmap.getWidth(), 1);
            }
        };
    }

    @Override
    public int dispatch(Snapshot session, int op, long argumentMs) {
        MediaController.TransportControls controls = ((MediaController) session.handle).getTransportControls();
        switch (op) {
            case Protocol.OP_PLAY:
                controls.play();
                break;
            case Protocol.OP_PAUSE:
                controls.pause();
                break;
            case Protocol.OP_NEXT:
                controls.skipToNext();
                break;
            case Protocol.OP_PREVIOUS:
                controls.skipToPrevious();
                break;
            case Protocol.OP_SEEK:
                controls.seekTo(argumentMs);
                break;
            case Protocol.OP_SKIP_FORWARD:
                controls.fastForward();
                break;
            case Protocol.OP_SKIP_BACKWARD:
                controls.rewind();
                break;
            case Protocol.OP_STOP:
                controls.stop();
                break;
            default:
                return Protocol.STATUS_FAILED;
        }
        return Protocol.STATUS_SENT;
    }
}
