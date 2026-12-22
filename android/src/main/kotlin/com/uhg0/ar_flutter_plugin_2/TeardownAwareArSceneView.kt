package com.uhg0.ar_flutter_plugin_2

import android.content.Context
import android.opengl.EGL14
import android.opengl.EGLContext
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.lifecycle.Lifecycle
import com.google.ar.core.Session
import io.github.sceneview.SceneView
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

    /** Runs on the main thread right before the Engine goes, so the owner can free what it created on it. */
    var onBeforeDestroy: (() -> Unit)? = null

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
        val wasAlive = !isDestroyed
        if (wasAlive) {
            onBeforeDestroy?.let { hook -> runCatching(hook).onFailure { Log.w(TAG, "AR teardown hook failed", it) } }
            onBeforeDestroy = null
            // SceneView 2.3.0 to 2.3.4: MaterialLoader builds its own UbershaderProvider, whose
            // decompressed material archive is 16 MB, and MaterialLoader.destroy()
            // never frees it (ModelLoader frees its own). Measured 2026-10-26 with
            // heapprofd: two 16 MB archives per AR view, one freed.
            runCatching {
                materialLoader.ubershaderProvider.destroyMaterials()
                materialLoader.ubershaderProvider.destroy()
            }.onFailure { Log.w(TAG, "ubershader provider teardown failed", it) }
        }
        // The last Frame pins native camera data until Frame.finalize(); drop it
        // so the frame and the session wrapper become unreachable right away.
        runCatching { frame = null }
        val eglDisplay = EGL14.eglGetCurrentDisplay()
        val eglContext = EGL14.eglGetCurrentContext()
        val eglDrawSurface = EGL14.eglGetCurrentSurface(EGL14.EGL_DRAW)
        val ownsCurrentContext = eglContext != EGL14.EGL_NO_CONTEXT && eglContext == sceneViewEglContext()
        super.destroy()
        // The session, and its camera, closes on a worker thread from here on.
        if (wasAlive) ArSessionCoordinator.noteSceneViewDestroyed()
        // SceneView destroys its EGL context but leaves it current on this thread and
        // never destroys the 1x1 pbuffer it made current, so the driver keeps both
        // (about 1 MB per view) until the process dies. Since 2.3.4 a Filament backend
        // that is still busy defers the engine and the context to a later main-thread
        // message; the engine renders on its own context, so releasing this one now is
        // still safe, and the deferred destroy then frees a context nobody holds.
        if (ownsCurrentContext && EGL14.eglGetCurrentContext() == eglContext) {
            runCatching {
                EGL14.eglMakeCurrent(eglDisplay, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
                if (eglDrawSurface != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(eglDisplay, eglDrawSurface)
            }.onFailure { Log.w(TAG, "EGL teardown failed", it) }
        }
    }

    /** SceneView keeps the shared context it created in a private field; nothing else exposes it. */
    private fun sceneViewEglContext(): EGLContext? = runCatching {
        SceneView::class.java.getDeclaredField("defaultEglContext").apply { isAccessible = true }.get(this) as? EGLContext
    }.getOrNull()

    private companion object {
        const val TAG = "SceneViewCompat"
    }
}
