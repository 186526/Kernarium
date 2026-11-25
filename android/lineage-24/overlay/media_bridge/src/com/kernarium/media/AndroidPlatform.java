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
import java.util.concurrent.Executor;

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
        final MediaController.Callback callback;
        int state = -1;
        long changedAtMs;

        Watched(MediaController controller, MediaController.Callback callback) {
            this.controller = controller;
            this.callback = callback;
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
            MediaSession.Token token = controller.getSessionToken();
            present.put(token, Boolean.TRUE);
            Watched entry = watched.get(token);
            if (entry == null) {
                entry = watch(controller, token, now);
            }
            PlaybackState state = controller.getPlaybackState();
            int code = state == null ? 0 : state.getState();
            if (code != entry.state) {
                entry.state = code;
                entry.changedAtMs = now;
            }
            candidates.add(new SessionChoice.Candidate(entry, controller.getPackageName(), token.equals(key),
                    Snapshot.isPlayingState(code), entry.changedAtMs));
        }
        for (Iterator<Map.Entry<MediaSession.Token, Watched>> it = watched.entrySet().iterator(); it.hasNext();) {
            Map.Entry<MediaSession.Token, Watched> gone = it.next();
            if (!present.containsKey(gone.getKey())) {
                gone.getValue().controller.unregisterCallback(gone.getValue().callback);
                it.remove();
            }
        }
        SessionChoice.Candidate chosen = SessionChoice.choose(candidates);
        return chosen == null ? null : snapshot(((Watched) chosen.handle).controller);
    }

    private Watched watch(MediaController controller, MediaSession.Token token, long now) {
        MediaController.Callback callback = new MediaController.Callback() {
            @Override
            public void onPlaybackStateChanged(PlaybackState state) {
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
        controller.registerCallback(callback, handler);
        Watched entry = new Watched(controller, callback);
        entry.changedAtMs = now;
        watched.put(token, entry);
        return entry;
    }

    private static Snapshot snapshot(MediaController controller) {
        PlaybackState state = controller.getPlaybackState();
        MediaMetadata metadata = controller.getMetadata();
        MediaController.PlaybackInfo info = controller.getPlaybackInfo();
        int code = state == null ? 0 : state.getState();
        long duration = metadata == null ? -1 : metadata.getLong(MediaMetadata.METADATA_KEY_DURATION);
        float speed = state == null ? 0f : state.getPlaybackSpeed();
        long position = state == null ? -1 : Position.now(state.getPosition(), state.getLastPositionUpdateTime(),
                SystemClock.elapsedRealtime(), speed, Snapshot.advancesState(code), duration);
        AudioAttributes attributes = info == null ? null : info.getAudioAttributes();
        return new Snapshot(controller.getPackageName(), code, position, speed, state == null ? 0 : state.getActions(),
                attributes == null ? 0 : attributes.getUsage(), attributes == null ? 0 : attributes.getContentType(),
                info == null ? 0 : info.getPlaybackType(), first(metadata, MediaMetadata.METADATA_KEY_TITLE,
                        MediaMetadata.METADATA_KEY_DISPLAY_TITLE),
                first(metadata, MediaMetadata.METADATA_KEY_ARTIST, MediaMetadata.METADATA_KEY_ALBUM_ARTIST,
                        MediaMetadata.METADATA_KEY_DISPLAY_SUBTITLE),
                first(metadata, MediaMetadata.METADATA_KEY_ALBUM), duration, artworkOf(metadata), controller);
    }

    /** The first of the keys that has a text: a metadata field that an application left out is empty. */
    private static String first(MediaMetadata metadata, String... keys) {
        if (metadata != null) {
            for (String key : keys) {
                String text = metadata.getString(key);
                if (text != null && !text.isEmpty()) {
                    return text;
                }
            }
        }
        return null;
    }

    private static Bitmap artworkOf(MediaMetadata metadata) {
        if (metadata != null) {
            for (String key : ARTWORK_KEYS) {
                Bitmap bitmap = metadata.getBitmap(key);
                if (bitmap != null) {
                    return bitmap;
                }
            }
        }
        return null;
    }

    @Override
    public PixelSource loadArtwork(Object key) {
        Bitmap bitmap = (Bitmap) key;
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
