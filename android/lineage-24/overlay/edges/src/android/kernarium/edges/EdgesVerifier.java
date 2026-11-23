// SPDX-License-Identifier: Apache-2.0
package android.kernarium.edges;

/**
 * Compares what the display shows with what the request requires, for the display's actual mode and rotation.
 *
 * <p>The comparison is containment, never size: an edge's bounds must hold the required bounds on every side and may
 * reach at most {@link #TOLERANCE} pixels beyond them, so that a bound shifted sideways by one pixel, edges swapped
 * or a padding that changed alone fails even when the sizes match. A safe inset or a radius passes at the required
 * value or up to {@link #TOLERANCE} pixels more, never less. The builder puts every required edge on a whole pixel,
 * so the framework's rounding of the path's bounds is exact and a shortfall is never rounding.
 */
final class EdgesVerifier {
    /** The pixels a display may show beyond what is required. */
    static final int TOLERANCE = 2;
    /** Edge and corner order: left, top, right, bottom; top left, top right, bottom right, bottom left. */
    static final int LEFT = 0;
    static final int TOP = 1;
    static final int RIGHT = 2;
    static final int BOTTOM = 3;

    private EdgesVerifier() {
    }

    /** What a display shows, in its own rotation: the same facts the framework gives an application. */
    static final class Observed {
        /** The display's size in this rotation. */
        int width;
        int height;
        /** The rotation, {@code Surface.ROTATION_0} to {@code ROTATION_270} as 0 to 3. */
        int rotation;
        /** Each edge's bounding rectangle {left, top, right, bottom}; null or all zeros when the edge has none. */
        final int[][] bounds = new int[4][];
        /** The cutout's safe insets {left, top, right, bottom}. */
        int[] insets = new int[4];
        /** Each corner's radius (0 when there is none), by corner order, and its centre {x, y}. */
        final int[] radius = new int[4];
        final int[][] center = new int[4][];
        /** The corner padding of the status bar's content in pixels. */
        int padding;
        /** The display's density, and its largest mode in physical pixels (rotation 0): what the shape depends on. */
        int densityDpi;
        int maxWidth;
        int maxHeight;

        /** The display's current mode at rotation 0, as the builder takes it. */
        EdgesShape.Display mode() {
            boolean flipped = (rotation & 1) != 0;
            int w = flipped ? height : width;
            int h = flipped ? width : height;
            return new EdgesShape.Display(w, h, densityDpi, maxWidth > 0 ? maxWidth : w, maxHeight > 0 ? maxHeight : h);
        }
    }

    /** What a reading of the display says about a body. */
    static final class Result {
        static final int SHOWN = 0;
        static final int DIFFERS = 1;
        static final int OUT_OF_RANGE = 2;
        static final Result OK = new Result(SHOWN, null);

        final int kind;
        /** What differed, or why the body does not fit; null when the display shows the body. */
        final String text;

        private Result(int kind, String text) {
            this.kind = kind;
            this.text = text;
        }

        static Result differs(String text) {
            return new Result(DIFFERS, text);
        }

        static Result outOfRange(String text) {
            return new Result(OUT_OF_RANGE, text);
        }

        boolean shown() {
            return kind == SHOWN;
        }

        boolean outOfRange() {
            return kind == OUT_OF_RANGE;
        }
    }

    /**
     * A body to verify: judged in the display the readings come from, which can change its mode, its density or its
     * largest mode between a request and its verification. The shape is built again from the body whenever any of them
     * differs from the display the shape was built for; a body that does not fit the display now is not a failure of
     * the body.
     */
    static final class Target {
        final EdgesRequest.Body body;
        private EdgesShape.Shape shape;
        private EdgesShape.Display builtFor;

        Target(EdgesRequest.Body body, EdgesShape.Shape shape, EdgesShape.Display builtFor) {
            this.body = body;
            this.shape = shape;
            this.builtFor = builtFor;
        }

        /** The shape for the display, built again when it is not the one the shape was built for; null when the body does not fit it. */
        EdgesShape.Shape shapeFor(EdgesShape.Display display) {
            if (shape == null || !display.sameAs(builtFor)) {
                if (!EdgesShape.legal(body, display)) {
                    return null;
                }
                EdgesShape.Shape built = EdgesShape.build(body, display);
                if (built == null) {
                    return null;
                }
                shape = built;
                builtFor = display;
            }
            return shape;
        }

        /** The shape as last built, which the overlay carries. */
        EdgesShape.Shape shape() {
            return shape;
        }

        Result judge(Observed actual) {
            EdgesShape.Display mode = actual.mode();
            EdgesShape.Shape wanted = shapeFor(mode);
            if (wanted == null) {
                return Result.outOfRange("the body does not fit the display's mode " + mode.width + "x" + mode.height);
            }
            String mismatch = mismatch(wanted, actual);
            return mismatch == null ? Result.OK : Result.differs(mismatch);
        }

        /**
         * Judges a reading of the display. A reading that says the body does not fit is final only when the next
         * reading says the same: the display's size and its rotation are two reads of a display that is turning, and a
         * pair taken between them is no mode the display has. A pair that disagrees is not final either way.
         */
        Result judge(java.util.function.Supplier<Observed> readings) {
            Result first = judge(readings.get());
            if (!first.outOfRange()) {
                return first;
            }
            Result second = judge(readings.get());
            if (!second.outOfRange()) {
                return second;
            }
            return first.text.equals(second.text) ? first : Result.differs("the display changed its mode while it was read: " + second.text);
        }
    }

    /** The display's rectangle after turning the display by {@code rotation} quarter turns, as the framework turns it. */
    static int[] rotateRect(int[] r, int width, int height, int rotation) {
        switch (rotation) {
            case 1:
                return new int[] {r[1], width - r[2], r[3], width - r[0]};
            case 2:
                return new int[] {width - r[2], height - r[3], width - r[0], height - r[1]};
            case 3:
                return new int[] {height - r[3], r[0], height - r[1], r[2]};
            default:
                return r.clone();
        }
    }

    /** The edge a piece on {@code edge} at rotation 0 is on after {@code rotation} quarter turns. */
    static int rotatedEdge(int edge, int rotation) {
        return (edge - rotation + 4) % 4;
    }

    /** What a display must show for a shape: exact values, with no excess. */
    static Observed expected(EdgesShape.Shape shape, int rotation) {
        Observed out = new Observed();
        out.rotation = rotation;
        boolean flipped = (rotation & 1) != 0;
        out.width = flipped ? shape.height : shape.width;
        out.height = flipped ? shape.width : shape.height;
        if (shape.top != null) {
            out.bounds[rotatedEdge(TOP, rotation)] = rotateRect(shape.top, shape.width, shape.height, rotation);
            out.insets[rotatedEdge(TOP, rotation)] = shape.top[3];
        }
        if (shape.bottom != null) {
            out.bounds[rotatedEdge(BOTTOM, rotation)] = rotateRect(shape.bottom, shape.width, shape.height, rotation);
            out.insets[rotatedEdge(BOTTOM, rotation)] = shape.height - shape.bottom[1];
        }
        int[] radii = {shape.bodyRadiusTop, shape.bodyRadiusTop, shape.bodyRadiusBottom, shape.bodyRadiusBottom};
        for (int corner = 0; corner < 4; corner++) {
            int turned = (corner - rotation + 4) % 4;
            out.radius[turned] = radii[corner];
        }
        for (int corner = 0; corner < 4; corner++) {
            out.center[corner] = cornerCenter(corner, out.radius[corner], out.width, out.height);
        }
        out.padding = shape.bodyPadding;
        return out;
    }

    /** A corner's centre for a radius in a display of the size; {0, 0} where there is no corner. */
    static int[] cornerCenter(int corner, int radius, int width, int height) {
        if (radius <= 0) {
            return new int[] {0, 0};
        }
        switch (corner) {
            case 0:
                return new int[] {radius, radius};
            case 1:
                return new int[] {width - radius, radius};
            case 2:
                return new int[] {width - radius, height - radius};
            default:
                return new int[] {radius, height - radius};
        }
    }

    private static boolean empty(int[] r) {
        return r == null || r[2] <= r[0] || r[3] <= r[1];
    }

    /**
     * What differs between the display and the shape, or null when the display shows the shape: the first
     * difference, named, so that the answer's log line says which.
     */
    static String mismatch(EdgesShape.Shape shape, Observed actual) {
        Observed want = expected(shape, actual.rotation);
        if (actual.width != want.width || actual.height != want.height) {
            return "display " + actual.width + "x" + actual.height + " is not " + want.width + "x" + want.height;
        }
        String[] edges = {"left", "top", "right", "bottom"};
        for (int edge = 0; edge < 4; edge++) {
            int[] need = want.bounds[edge];
            int[] have = actual.bounds[edge];
            if (need == null) {
                if (!empty(have)) {
                    return edges[edge] + " bounds " + show(have) + " where none is required";
                }
            } else if (empty(have)) {
                return edges[edge] + " bounds are empty, required " + show(need);
            } else if (have[0] > need[0] || have[1] > need[1] || have[2] < need[2] || have[3] < need[3]) {
                return edges[edge] + " bounds " + show(have) + " do not contain " + show(need);
            } else if (need[0] - have[0] > TOLERANCE || need[1] - have[1] > TOLERANCE
                    || have[2] - need[2] > TOLERANCE || have[3] - need[3] > TOLERANCE) {
                return edges[edge] + " bounds " + show(have) + " reach beyond " + show(need);
            }
            int inset = actual.insets == null ? 0 : actual.insets[edge];
            if (inset < want.insets[edge] || inset > want.insets[edge] + TOLERANCE) {
                return edges[edge] + " inset " + inset + " is not " + want.insets[edge];
            }
        }
        for (int corner = 0; corner < 4; corner++) {
            int need = want.radius[corner];
            int have = actual.radius[corner];
            if (have < need || have > need + TOLERANCE) {
                return "corner " + corner + " radius " + have + " is not " + need;
            }
            if (need > 0) {
                int[] at = actual.center[corner];
                int[] expect = want.center[corner];
                if (at == null || Math.abs(at[0] - expect[0]) > TOLERANCE || Math.abs(at[1] - expect[1]) > TOLERANCE) {
                    return "corner " + corner + " centre " + (at == null ? "none" : at[0] + "," + at[1]) + " is not "
                            + expect[0] + "," + expect[1];
                }
            }
        }
        if (actual.padding < want.padding || actual.padding > want.padding + TOLERANCE) {
            return "padding " + actual.padding + " is not " + want.padding;
        }
        return null;
    }

    private static String show(int[] r) {
        return r == null ? "none" : "[" + r[0] + "," + r[1] + " " + r[2] + "," + r[3] + "]";
    }
}
