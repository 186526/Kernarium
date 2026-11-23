// SPDX-License-Identifier: Apache-2.0
package android.kernarium.edges;

/**
 * Everything the helper's logic needs from the platform, so that the logic runs on a plain JVM against a fake
 * overlay manager and a fake clock. {@link EdgesApplier} is the Android implementation.
 */
interface EdgesPorts {
    /** A step of the overlay manager or the display that failed (a refused call, a transaction that did not commit). */
    final class EdgesException extends Exception {
        private static final long serialVersionUID = 1L;

        EdgesException(String message, Throwable cause) {
            super(message, cause);
        }

        EdgesException(String message) {
            super(message);
        }
    }

    /** Whether each of the helper's two slots exists and is enabled. */
    final class Slots {
        final boolean existsA;
        final boolean enabledA;
        final boolean existsB;
        final boolean enabledB;

        Slots(boolean existsA, boolean enabledA, boolean existsB, boolean enabledB) {
            this.existsA = existsA;
            this.enabledA = enabledA;
            this.existsB = existsB;
            this.enabledB = enabledB;
        }

        boolean exists(String slot) {
            return EdgesEngine.SLOT_A.equals(slot) ? existsA : existsB;
        }

        boolean enabled(String slot) {
            return exists(slot) && (EdgesEngine.SLOT_A.equals(slot) ? enabledA : enabledB);
        }
    }

    /** A display listener that was registered before a commit, so that no change after it is missed. */
    interface Verification {
        /**
         * Waits up to the timeout for the display to show the target and returns the verdict of an
         * {@link EdgesVerifier.Tracker}: {@link EdgesVerifier.Result#OK} when it does, a failure of the body, or no
         * verdict when the display changed its mode underneath the verification. Reads once as soon as it is called,
         * then on each display change.
         */
        EdgesVerifier.Result await(EdgesVerifier.Target target, long timeoutMillis);

        /** Unregisters the listener; safe after {@link #await} and more than once. */
        void close();
    }

    /** The request: the setting's value, or null when it has none. */
    String readRequest();

    /** The answer property's value, empty when unset. */
    String readAnswer();

    void writeAnswer(String line);

    /** The id of the user this process runs as. */
    int userId();

    /** Milliseconds since the device booted. */
    long elapsedRealtime();

    /** Waits; a fake clock advances by it. */
    void sleep(long millis);

    /** Something that is the same for one boot and differs at the next. */
    String bootToken();

    /** The image's build fingerprint. */
    String fingerprint();

    /** The display's current mode and largest mode. */
    EdgesShape.Display display();

    /** Whether each slot exists and is enabled, as the overlay manager says. */
    Slots slots();

    /** Removes a registered slot, in a transaction of its own. */
    void unregister(String slot) throws EdgesException;

    /** Registers a slot with the shape's five resources, in a transaction of its own. Registration enables nothing. */
    void register(String slot, EdgesShape.Shape shape) throws EdgesException;

    /** Registers the display listener of a verification; call it before the commit. */
    Verification beginVerification();

    /**
     * One transaction that enables the first slot and disables the second; either may be null. A slot that does not
     * exist is never named: the overlay manager refuses the whole transaction for it.
     */
    void commit(String enable, String disable) throws EdgesException;

    /** Whether the display shows the target now, waiting up to the timeout for it. */
    EdgesVerifier.Result check(EdgesVerifier.Target target, long timeoutMillis);
}
