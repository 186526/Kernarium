// SPDX-License-Identifier: Apache-2.0
package com.kernarium.media;

/** A picture the tool reads one row at a time, so that it never holds more than the scaled result. */
interface PixelSource {
    int width();

    int height();

    /** Fills {@code argb[0 .. width)} with row {@code y}: straight (not premultiplied) 0xAARRGGBB. */
    void readRow(int y, int[] argb) throws Exception;
}
