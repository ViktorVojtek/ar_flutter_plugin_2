package com.uhg0.ar_flutter_plugin_2

import android.content.Context
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.lifecycle.Lifecycle
import com.google.ar.core.Session
import io.github.sceneview.ar.ARSceneView

/**
 * ARSceneView whose teardown lets ARCore release its memory promptly.
 *
 * Flutter removes a platform view from its parent before it calls
 * PlatformView.dispose(), and SceneView 2.3.0 reacts to the detach by
 * destroying the Filament engine and the EGL context and by closing the ARCore
 * session on a throwaway thread. By then nobody has paused the session: the
 * plugin's dispose() runs after the detach and has to skip the pause (the EGL
 * context is gone), and the Dart `pause` arrives later still. The session
 * wrapper and the last Frame it holds are freed only by finalizers, so every
 * open/close left about 12 MB of native heap behind until a Java GC happened
 * to run.
 *
 * onDetachedFromWindow() is the one point where the view is still attached,
 * the EGL context is still current and the session is still resumed, so the
 * pause happens here, before the library's self-destroy.
 */
internal class TeardownAwareArSceneView(
    context: Context,
    sharedActivity: ComponentActivity?,
    sharedLifecycle: Lifecycle?,
    onSessionCreated: (Session) -> Unit,
    onSessionFailed: (Exception) -> Unit,
) : ARSceneView(
    context = context,
    sharedActivity = sharedActivity,
    sharedLifecycle = sharedLifecycle,
    onSessionCreated = onSessionCreated,
    onSessionFailed = onSessionFailed,
) {
    /** SceneView keeps isDestroyed protected; the plugin must not destroy nodes on a dead engine. */
    val engineDestroyed: Boolean
        get() = isDestroyed

    override fun onDetachedFromWindow() {
        val liveSession = if (isDestroyed) null else session
        if (liveSession != null) {
            runCatching { liveSession.pause() }
                .onSuccess { Log.i(TAG, "AR session paused before destroy") }
                .onFailure { Log.w(TAG, "AR session pause before destroy failed", it) }
        }
        super.onDetachedFromWindow()
    }

    override fun destroy() {
        // The last Frame pins native camera data until Frame.finalize(); drop it
        // so the frame and the session wrapper become unreachable right away.
        runCatching { frame = null }
        super.destroy()
    }

    private companion object {
        const val TAG = "SceneViewCompat"
    }
}
