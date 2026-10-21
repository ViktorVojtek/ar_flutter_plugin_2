package com.uhg0.ar_flutter_plugin_2

/**
 * The one uncaught exception the plugin may swallow: a Camera2 worker that stops repeating
 * requests on a capture session another thread has already closed, while an AR view is
 * torn down or replaced (AR_CRASH_REPORT.md, Dec 2025):
 *
 *     java.lang.IllegalStateException: Session has been closed; further changes are illegal.
 *         at android.hardware.camera2.impl.CameraCaptureSessionImpl.checkNotClosed
 *         at android.hardware.camera2.impl.CameraCaptureSessionImpl.stopRepeating
 *
 * The same race against an already closed camera fails in
 * CameraDeviceImpl.checkIfCameraClosedOrInError. Anything else is a real crash.
 */
internal object CameraSessionRace {
    private const val CAMERA2_IMPL = "android.hardware.camera2.impl."
    private val closedChecks = setOf("checkNotClosed", "checkIfCameraClosedOrInError")

    fun matches(throwable: Throwable): Boolean =
        generateSequence(throwable) { it.cause }.take(8).any { t ->
            t is IllegalStateException && t.stackTrace.any {
                it.className.startsWith(CAMERA2_IMPL) && it.methodName in closedChecks
            }
        }
}
