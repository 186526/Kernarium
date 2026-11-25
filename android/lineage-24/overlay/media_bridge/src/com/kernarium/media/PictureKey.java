// SPDX-License-Identifier: Apache-2.0
package com.kernarium.media;

import java.util.function.IntBinaryOperator;

/**
 * What names a session's picture between two reads: its size, a hash of a grid of its pixels, and a
 * hash of the track's text, not the object that the platform handed over. Every Binder read of a
 * session's metadata unparcels a new Bitmap, so the object says nothing of whether the picture is
 * the one before; the grid is cheap (at most {@value #GRID} by {@value #GRID} pixels) and the text
 * makes a change of track always convert again, whatever the grid says. Two pictures that agree on
 * all three are one picture to the tool, and the digest of the converted picture, not this key,
 * decides what the host is sent.
 */
final class PictureKey {
    static final int GRID = 16;

    /** What {@link Bridge.Platform#loadArtwork} needs to read the picture. */
    final Object handle;
    final int width;
    final int height;
    private final long sample;

    private PictureKey(Object handle, int width, int height, long sample) {
        this.handle = handle;
        this.width = width;
        this.height = height;
        this.sample = sample;
    }

    /** The key of a picture of this size, sampled through {@code pixelAt(x, y)}, of the track whose text hashes to {@code text}. */
    static PictureKey of(Object handle, int width, int height, IntBinaryOperator pixelAt, long text) {
        long hash = 0xcbf29ce484222325L ^ text;
        for (int row = 0; row < GRID; row++) {
            int y = height <= 1 ? 0 : (int) ((long) row * (height - 1) / (GRID - 1));
            for (int column = 0; column < GRID; column++) {
                int x = width <= 1 ? 0 : (int) ((long) column * (width - 1) / (GRID - 1));
                hash = (hash ^ (pixelAt.applyAsInt(x, y) & 0xFFFFFFFFL)) * 0x100000001b3L;
            }
        }
        return new PictureKey(handle, width, height, hash);
    }

    /** A key that equals no other: the picture cannot be sampled, so each read of it is a new one. */
    static PictureKey unique(Object handle, int width, int height) {
        return new PictureKey(handle, width, height, System.nanoTime() ^ System.identityHashCode(handle));
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof PictureKey)) {
            return false;
        }
        PictureKey key = (PictureKey) other;
        return width == key.width && height == key.height && sample == key.sample;
    }

    @Override
    public int hashCode() {
        return (int) (sample ^ (sample >>> 32)) * 31 + width * 7 + height;
    }
}
