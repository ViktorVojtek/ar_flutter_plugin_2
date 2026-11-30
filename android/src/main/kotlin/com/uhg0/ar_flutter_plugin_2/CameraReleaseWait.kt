package com.uhg0.ar_flutter_plugin_2

/**
 * How long a new AR view holds the main thread before it opens the camera.
 *
 * A destroyed ARSceneView closes its ARCore session, and with it the camera, on a
 * worker thread; a session opened over that close races Camera2. The view factory
 * used to sleep 300 ms on every open for this, a quarter of the open stall measured
 * 2026-11-26 on a POCO M3 Pro (median 1.18 s), although an open usually comes many
 * seconds after the last close. Now only the rest of a one-second window since the
 * last destroy is waited out, and never more than the old 300 ms.
 */
internal object CameraReleaseWait {
    const val WINDOW_MS = 1_000L
    const val MAX_WAIT_MS = 300L

    /** [sinceDestroyMs] is null when no AR view was destroyed in this process. */
    fun millis(sinceDestroyMs: Long?): Long =
        if (sinceDestroyMs == null) 0 else (WINDOW_MS - sinceDestroyMs).coerceIn(0, MAX_WAIT_MS)
}
