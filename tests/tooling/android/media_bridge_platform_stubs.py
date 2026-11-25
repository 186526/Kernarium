#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Stand-ins for the platform classes that the media bridge's glue (AndroidPlatform, Main) names.

The image build compiles the glue against the platform; nothing on the host has the platform. Each class below is
shaped after the platform's own declaration of what the glue calls, so that javac can reject a call to a method that
does not exist, a wrong argument or an unhandled exception. A stand-in proves the glue's names and types, not its
behaviour: behaviour is the guest test's (tests/integration/android/run_android_media_bridge.py). Every method
returns a neutral value.
"""

from __future__ import annotations
__import__("sys").dont_write_bytecode = True

import pathlib

STUBS = {
    'android/content/Context.java':
        'package android.content; public abstract class Context { public abstract String getPackageName(); public String getOpPackageName(){return null;} public abstract Object getSystemService(String name); public final <T> T getSystemService(Class<T> c){return null;} }',
    'android/content/ContextWrapper.java':
        'package android.content; public class ContextWrapper extends Context { public ContextWrapper(Context base){} public String getPackageName(){return null;} public Object getSystemService(String name){return null;} }',
    'android/graphics/Bitmap.java':
        'package android.graphics; public final class Bitmap { public enum Config { ALPHA_8, ARGB_8888, HARDWARE } public Config getConfig(){return null;} public int getWidth(){return 0;} public int getHeight(){return 0;} public void getPixels(int[] p, int o, int s, int x, int y, int w, int h){} }',
    'android/media/AudioAttributes.java':
        'package android.media; public final class AudioAttributes { public int getUsage(){return 0;} public int getContentType(){return 0;} }',
    'android/media/MediaMetadata.java':
        'package android.media; public final class MediaMetadata { public static final String METADATA_KEY_TITLE="t", METADATA_KEY_DISPLAY_TITLE="dt", METADATA_KEY_ARTIST="ar", METADATA_KEY_ALBUM_ARTIST="aa", METADATA_KEY_DISPLAY_SUBTITLE="ds", METADATA_KEY_ALBUM="al", METADATA_KEY_DURATION="du", METADATA_KEY_ALBUM_ART="aart", METADATA_KEY_ART="art", METADATA_KEY_DISPLAY_ICON="di"; public String getString(String k){return null;} public long getLong(String k){return 0;} public android.graphics.Bitmap getBitmap(String k){return null;} }',
    'android/media/session/MediaSession.java':
        'package android.media.session; public final class MediaSession { public static final class Token { } }',
    'android/media/session/PlaybackState.java':
        'package android.media.session; public final class PlaybackState { public int getState(){return 0;} public long getPosition(){return 0;} public long getLastPositionUpdateTime(){return 0;} public float getPlaybackSpeed(){return 0;} public long getActions(){return 0;} }',
    'android/media/session/MediaController.java':
        'package android.media.session; public final class MediaController {\n'
        ' public static final class PlaybackInfo { public int getPlaybackType(){return 0;} public android.media.AudioAttributes getAudioAttributes(){return null;} }\n'
        ' public abstract static class Callback { public void onPlaybackStateChanged(PlaybackState s){} public void onMetadataChanged(android.media.MediaMetadata m){} public void onAudioInfoChanged(PlaybackInfo i){} public void onSessionDestroyed(){} }\n'
        ' public static final class TransportControls { public void play(){} public void pause(){} public void stop(){} public void seekTo(long p){} public void fastForward(){} public void rewind(){} public void skipToNext(){} public void skipToPrevious(){} }\n'
        ' public MediaSession.Token getSessionToken(){return null;} public String getPackageName(){return null;} public PlaybackState getPlaybackState(){return null;} public android.media.MediaMetadata getMetadata(){return null;} public PlaybackInfo getPlaybackInfo(){return null;} public TransportControls getTransportControls(){return null;} public void registerCallback(Callback c, android.os.Handler h){} public void unregisterCallback(Callback c){} }',
    'android/media/session/MediaSessionManager.java':
        'package android.media.session; public final class MediaSessionManager {\n'
        ' public interface OnActiveSessionsChangedListener { void onActiveSessionsChanged(java.util.List<MediaController> controllers); }\n'
        ' public interface OnMediaKeyEventSessionChangedListener { void onMediaKeyEventSessionChanged(String packageName, MediaSession.Token sessionToken); }\n'
        ' public MediaSessionManager(android.content.Context c){} public java.util.List<MediaController> getActiveSessions(android.content.ComponentName n){return null;} public MediaSession.Token getMediaKeyEventSession(){return null;}\n'
        ' public void addOnActiveSessionsChangedListener(OnActiveSessionsChangedListener l, android.content.ComponentName n, android.os.Handler h){}\n'
        ' public void addOnMediaKeyEventSessionChangedListener(java.util.concurrent.Executor e, OnMediaKeyEventSessionChangedListener l){} }',
    'android/media/MediaServiceManager.java':
        'package android.media; public class MediaServiceManager { public MediaServiceManager(){} }',
    'android/media/MediaFrameworkPlatformInitializer.java':
        'package android.media; public class MediaFrameworkPlatformInitializer { private MediaFrameworkPlatformInitializer(){} public static void setMediaServiceManager(MediaServiceManager m){} }',
    'android/content/ComponentName.java':
        'package android.content; public class ComponentName { }',
    'android/os/Handler.java':
        'package android.os; public class Handler { public Handler(Looper l){} public boolean post(Runnable r){return true;} }',
    'android/os/HandlerThread.java':
        'package android.os; public class HandlerThread extends Thread { public HandlerThread(String n){} public Looper getLooper(){return null;} }',
    'android/os/Looper.java':
        'package android.os; public class Looper { }',
    'android/os/SystemClock.java':
        'package android.os; public class SystemClock { public static long uptimeMillis(){return 0;} public static long elapsedRealtime(){return 0;} }',
}


def write_stubs(directory: pathlib.Path) -> list[pathlib.Path]:
    """Writes every stand-in under `directory` and returns their paths."""
    paths = []
    for name, text in STUBS.items():
        path = directory / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text + "\n", encoding="utf-8")
        paths.append(path)
    return paths
