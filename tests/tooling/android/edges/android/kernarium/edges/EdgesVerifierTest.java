// SPDX-License-Identifier: GPL-2.0-or-later
package android.kernarium.edges;

/**
 * The comparison of what a display shows with what a request requires (review R2 and its re-check): containment of
 * the required bounds on every side, at most two pixels of excess, nothing short, in the display's own mode and
 * rotation, on synthetic displays.
 */
public final class EdgesVerifierTest {
    private static int checks;

    private static void check(boolean condition, String what) {
        checks++;
        if (!condition) {
            throw new AssertionError(what);
        }
    }

    private static EdgesShape.Shape shape(String body, int width, int height) {
        EdgesRequest.Parsed parsed = EdgesRequest.parse("v=1 n=00000000 g=1 m=a " + body);
        EdgesShape.Display display = new EdgesShape.Display(width, height, 320);
        check(EdgesShape.legal(parsed.body, display), body + " is legal");
        return EdgesShape.build(parsed.body, display);
    }

    private static final String ISLAND = "top=0,28,200,73 bottom=322,68 rt=124 rb=124 pad=37";

    private static void accepts(EdgesShape.Shape shape, EdgesVerifier.Observed seen, String what) {
        String problem = EdgesVerifier.mismatch(shape, seen);
        check(problem == null, what + ": " + problem);
    }

    private static void refuses(EdgesShape.Shape shape, EdgesVerifier.Observed seen, String what) {
        check(EdgesVerifier.mismatch(shape, seen) != null, what);
    }

    private static void shifted(EdgesShape.Shape shape) {
        // The required top bound of a 200 wide piece on 804 px is x [302, 502).
        check(shape.top[0] == 302 && shape.top[2] == 502, "the required bound is [302, 502): " + shape.top[0] + " " + shape.top[2]);
        accepts(shape, EdgesVerifier.expected(shape, 0), "the exact display");
        // A capsule shifted sideways at the same size fails: its left edge is past the required one.
        EdgesVerifier.Observed seen = EdgesVerifier.expected(shape, 0);
        seen.bounds[1] = new int[] {303, 28, 503, 101};
        refuses(shape, seen, "shifted right by one pixel");
        seen.bounds[1] = new int[] {301, 28, 501, 101};
        refuses(shape, seen, "shifted left by one pixel (the right edge is short)");
        // One pixel short on any side.
        int[][] shortened = {{303, 28, 502, 101}, {302, 29, 502, 101}, {302, 28, 501, 101}, {302, 28, 502, 100}};
        for (int[] bound : shortened) {
            seen = EdgesVerifier.expected(shape, 0);
            seen.bounds[1] = bound;
            refuses(shape, seen, "one pixel short: " + java.util.Arrays.toString(bound));
        }
        // Up to two pixels of excess pass, three do not.
        int[][] excess = {{300, 26, 504, 103}, {301, 27, 503, 102}};
        for (int[] bound : excess) {
            seen = EdgesVerifier.expected(shape, 0);
            seen.bounds[1] = bound;
            accepts(shape, seen, "excess within two pixels: " + java.util.Arrays.toString(bound));
        }
        int[][] beyond = {{299, 28, 502, 101}, {302, 25, 502, 101}, {302, 28, 505, 101}, {302, 28, 502, 104}};
        for (int[] bound : beyond) {
            seen = EdgesVerifier.expected(shape, 0);
            seen.bounds[1] = bound;
            refuses(shape, seen, "three pixels of excess: " + java.util.Arrays.toString(bound));
        }
        // The edges swapped: the top piece reported on the bottom and the band on the top.
        seen = EdgesVerifier.expected(shape, 0);
        int[] top = seen.bounds[1];
        seen.bounds[1] = seen.bounds[3];
        seen.bounds[3] = top;
        refuses(shape, seen, "swapped edges");
        // A piece where none is required, and none where one is.
        seen = EdgesVerifier.expected(shape, 0);
        seen.bounds[0] = new int[] {0, 100, 20, 300};
        refuses(shape, seen, "a bound on the left edge");
        seen = EdgesVerifier.expected(shape, 0);
        seen.bounds[3] = null;
        refuses(shape, seen, "no bound where the band is required");
        seen = EdgesVerifier.expected(shape, 0);
        seen.bounds[1] = new int[] {0, 0, 0, 0};
        refuses(shape, seen, "an empty bound where a piece is required");
    }

    private static void insetsRadiiPadding(EdgesShape.Shape shape) {
        EdgesVerifier.Observed seen = EdgesVerifier.expected(shape, 0);
        seen.insets[1] -= 1;
        refuses(shape, seen, "a top inset one pixel short");
        seen = EdgesVerifier.expected(shape, 0);
        seen.insets[3] -= 1;
        refuses(shape, seen, "a bottom inset one pixel short");
        seen = EdgesVerifier.expected(shape, 0);
        seen.insets[1] += 2;
        accepts(shape, seen, "a top inset two pixels over");
        seen.insets[1] += 1;
        refuses(shape, seen, "a top inset three pixels over");
        for (int corner = 0; corner < 4; corner++) {
            seen = EdgesVerifier.expected(shape, 0);
            seen.radius[corner] -= 1;
            refuses(shape, seen, "corner " + corner + " one pixel short");
            seen = EdgesVerifier.expected(shape, 0);
            seen.radius[corner] += 2;
            seen.center[corner] = EdgesVerifier.cornerCenter(corner, seen.radius[corner], seen.width, seen.height);
            accepts(shape, seen, "corner " + corner + " two pixels over");
            seen.radius[corner] += 1;
            seen.center[corner] = EdgesVerifier.cornerCenter(corner, seen.radius[corner], seen.width, seen.height);
            refuses(shape, seen, "corner " + corner + " three pixels over");
        }
        // Corners swapped in place with equal radii: the centres tell.
        seen = EdgesVerifier.expected(shape, 0);
        int[] c0 = seen.center[0];
        seen.center[0] = seen.center[1];
        seen.center[1] = c0;
        refuses(shape, seen, "swapped corner centres");
        // The padding alone.
        seen = EdgesVerifier.expected(shape, 0);
        seen.padding -= 1;
        refuses(shape, seen, "padding one pixel short");
        seen = EdgesVerifier.expected(shape, 0);
        seen.padding += 2;
        accepts(shape, seen, "padding two pixels over");
        seen.padding += 1;
        refuses(shape, seen, "padding three pixels over");
    }

    private static void rotations(EdgesShape.Shape shape) {
        for (int rotation = 0; rotation < 4; rotation++) {
            EdgesVerifier.Observed seen = EdgesVerifier.expected(shape, rotation);
            accepts(shape, seen, "rotation " + rotation);
            boolean flipped = rotation % 2 == 1;
            check(seen.width == (flipped ? shape.height : shape.width), "the rotated width");
            // The top piece is on the edge the framework turns it to; no other edge holds a bound but the band's.
            int topEdge = EdgesVerifier.rotatedEdge(EdgesVerifier.TOP, rotation);
            int bandEdge = EdgesVerifier.rotatedEdge(EdgesVerifier.BOTTOM, rotation);
            for (int edge = 0; edge < 4; edge++) {
                check((seen.bounds[edge] != null) == (edge == topEdge || edge == bandEdge), "rotation " + rotation + " edge " + edge);
            }
            // The wrong rotation fails.
            EdgesVerifier.Observed wrong = EdgesVerifier.expected(shape, (rotation + 1) % 4);
            wrong.rotation = rotation;
            wrong.width = seen.width;
            wrong.height = seen.height;
            refuses(shape, wrong, "the shape turned the wrong way at rotation " + rotation);
        }
        // The framework turns by a quarter turn this way: the top piece goes to the left edge at rotation 90.
        check(EdgesVerifier.rotatedEdge(EdgesVerifier.TOP, 1) == EdgesVerifier.LEFT, "top to left at 90");
        check(EdgesVerifier.rotatedEdge(EdgesVerifier.TOP, 3) == EdgesVerifier.RIGHT, "top to right at 270");
        check(EdgesVerifier.rotatedEdge(EdgesVerifier.BOTTOM, 2) == EdgesVerifier.TOP, "bottom to top at 180");
        EdgesVerifier.Observed ninety = EdgesVerifier.expected(shape, 1);
        // RotationUtils.rotateBounds at 90: left = top, top = width - right, right = bottom, bottom = width - left.
        int[] left = ninety.bounds[EdgesVerifier.LEFT];
        check(left[0] == shape.top[1] && left[1] == shape.width - shape.top[2] && left[2] == shape.top[3]
                && left[3] == shape.width - shape.top[0], "the top piece turned to the left edge");
        // The display's size is the rotated one: a result in the wrong size fails.
        EdgesVerifier.Observed size = EdgesVerifier.expected(shape, 0);
        size.height -= 1;
        refuses(shape, size, "a display of another size");
    }

    private static void cornersOnly() {
        EdgesShape.Shape corners = shape("top=- bottom=- rt=64 rb=64 pad=19", 800, 1200);
        accepts(corners, EdgesVerifier.expected(corners, 0), "corners only");
        EdgesVerifier.Observed seen = EdgesVerifier.expected(corners, 0);
        seen.bounds[1] = new int[] {10, 0, 50, 30};
        refuses(corners, seen, "a bound where there is none");
        seen = EdgesVerifier.expected(corners, 0);
        seen.insets[1] = 3;
        refuses(corners, seen, "an inset where there is none (3 px over)");
    }

    private static void oddWidth() {
        // An odd difference between the display and a centred piece is widened to whole pixels, so the framework's
        // rounding of the path's bounds cannot fall short.
        EdgesShape.Display odd = new EdgesShape.Display(393, 852, 160);
        EdgesRequest.Parsed parsed = EdgesRequest.parse("v=1 n=00000000 g=1 m=a top=0,14,96,37 bottom=- rt=0 rb=0 pad=0");
        EdgesShape.Shape shape = EdgesShape.build(parsed.body, odd);
        check(shape.top[2] - shape.top[0] == 97 && shape.top[0] == 148, "widened to whole pixels: " + java.util.Arrays.toString(shape.top));
        accepts(shape, EdgesVerifier.expected(shape, 0), "the widened piece");
        EdgesVerifier.Observed seen = EdgesVerifier.expected(shape, 0);
        seen.bounds[1] = new int[] {148, 14, 244, 51};
        refuses(shape, seen, "the unwidened piece is short on the right");
    }

    /** Review M1: a target follows the mode the display is in, for each rotation, and says when the body does not fit. */
    private static void targets() {
        EdgesShape.Shape island = shape(ISLAND, 804, 1748);
        EdgesRequest.Body body = EdgesRequest.parse("v=1 n=00000000 g=1 m=a " + ISLAND).body;
        EdgesShape.Display built = new EdgesShape.Display(804, 1748, 320);
        EdgesVerifier.Target target = new EdgesVerifier.Target(body, island, built);
        EdgesVerifier.Observed seen = EdgesVerifier.expected(island, 0);
        seen.densityDpi = 320;
        check(target.judge(seen).shown(), "the mode the shape was built for");
        // The display is now 804x1700: what it shows is the shape of that mode, which is not the first shape.
        EdgesShape.Shape shorter = shape(ISLAND, 804, 1700);
        check(EdgesVerifier.mismatch(island, EdgesVerifier.expected(shorter, 0)) != null, "the two modes show different shapes");
        for (int rotation = 0; rotation < 4; rotation++) {
            EdgesVerifier.Observed turned = EdgesVerifier.expected(shorter, rotation);
            turned.densityDpi = 320;
            EdgesVerifier.Target fresh = new EdgesVerifier.Target(body, island, built);
            EdgesVerifier.Result result = fresh.judge(turned);
            check(result.shown(), "the shape of the new mode, turned by " + rotation + ": " + result.text);
        }
        // A reading of the new mode that is wrong still fails.
        seen = EdgesVerifier.expected(shorter, 0);
        seen.densityDpi = 320;
        seen.padding += 9;
        check(target.judge(seen).kind == EdgesVerifier.Result.DIFFERS, "a wrong reading of the new mode differs");
        // A mode that does not take the body (a large screen takes corners only) is not a difference.
        EdgesVerifier.Observed large = new EdgesVerifier.Observed();
        large.width = 1668;
        large.height = 2420;
        large.densityDpi = 320;
        EdgesVerifier.Result outOfRange = target.judge(large);
        check(outOfRange.outOfRange() && !outOfRange.shown(), "a mode that does not take the body is out of range");
    }

    /** Review N3: the density is part of what a built shape stands for, so a change of it is read, not remembered. */
    private static void density() {
        EdgesShape.Shape island = shape(ISLAND, 804, 1748);
        EdgesRequest.Body body = EdgesRequest.parse("v=1 n=00000000 g=1 m=a " + ISLAND).body;
        EdgesShape.Display built = new EdgesShape.Display(804, 1748, 320);
        EdgesVerifier.Target target = new EdgesVerifier.Target(body, island, built);
        // The display is resized to 900x1800 while the padding settles: the shape is built again for that size.
        EdgesShape.Display resized = new EdgesShape.Display(900, 1800, 320);
        check(target.shapeFor(resized) != null && target.shape().width == 900, "the shape is built for the new size");
        // Then the density drops to 200 dpi at that size: a smallest width of 720 dp, a large screen, which takes corners only.
        EdgesShape.Display sparse = new EdgesShape.Display(900, 1800, 200);
        check(target.shapeFor(sparse) == null, "a density that makes the display a large screen does not take the island");
        EdgesVerifier.Observed seen = EdgesVerifier.expected(shape(ISLAND, 900, 1800), 0);
        seen.densityDpi = 200;
        check(target.judge(seen).outOfRange(), "a reading at the new density is out of range, not a shape that settled");
        // The same size at another density that still takes the body builds the shape again for it.
        EdgesShape.Display denser = new EdgesShape.Display(804, 1748, 480);
        EdgesVerifier.Target fresh = new EdgesVerifier.Target(body, island, built);
        check(fresh.shapeFor(denser) != null, "a density that still takes the body");
        check(fresh.shapeFor(new EdgesShape.Display(804, 1748, 200)) == null, "804x1748 at 200 dpi is 643 dp wide and takes no island");
    }

    /** The reading that is torn by a turning display: out of range is final only when the next reading says the same. */
    private static void twoReadings() {
        EdgesShape.Shape island = shape(ISLAND, 804, 1748);
        EdgesRequest.Body body = EdgesRequest.parse("v=1 n=00000000 g=1 m=a " + ISLAND).body;
        EdgesShape.Display built = new EdgesShape.Display(804, 1748, 320);
        EdgesVerifier.Observed good = EdgesVerifier.expected(island, 0);
        good.densityDpi = 320;
        // A reading that pairs the portrait size with a quarter turn is the landscape mode 1748x804, which takes no island.
        EdgesVerifier.Observed torn = EdgesVerifier.expected(island, 0);
        torn.densityDpi = 320;
        torn.rotation = 1;
        check(new EdgesVerifier.Target(body, island, built).judge(torn).outOfRange(), "the torn reading alone says out of range");
        int[] reads = {0};
        java.util.function.Supplier<EdgesVerifier.Observed> once = () -> reads[0]++ == 0 ? torn : good;
        EdgesVerifier.Result result = new EdgesVerifier.Target(body, island, built).judge(once);
        check(result.shown() && reads[0] == 2, "one torn reading is read again and the display shows the shape: " + result.text);
        reads[0] = 0;
        java.util.function.Supplier<EdgesVerifier.Observed> always = () -> {
            reads[0]++;
            return torn;
        };
        result = new EdgesVerifier.Target(body, island, built).judge(always);
        check(result.outOfRange() && reads[0] == 2, "two readings that agree end it: " + result.text);
        EdgesVerifier.Observed other = EdgesVerifier.expected(island, 0);
        other.densityDpi = 320;
        other.width = 900;
        other.height = 1800;
        other.rotation = 1;
        reads[0] = 0;
        java.util.function.Supplier<EdgesVerifier.Observed> changing = () -> reads[0]++ == 0 ? torn : other;
        result = new EdgesVerifier.Target(body, island, built).judge(changing);
        check(!result.outOfRange() && !result.shown(), "two readings of different modes are not final: " + result.text);
        reads[0] = 0;
        java.util.function.Supplier<EdgesVerifier.Observed> fine = () -> {
            reads[0]++;
            return good;
        };
        check(new EdgesVerifier.Target(body, island, built).judge(fine).shown() && reads[0] == 1, "a reading that is not out of range is read once");
    }

    public static void main(String[] args) {
        targets();
        density();
        twoReadings();
        EdgesShape.Shape island = shape(ISLAND, 804, 1748);
        shifted(island);
        insetsRadiiPadding(island);
        rotations(island);
        cornersOnly();
        oddWidth();
        System.out.println(checks + " checks");
        System.out.println("PASS");
    }
}
