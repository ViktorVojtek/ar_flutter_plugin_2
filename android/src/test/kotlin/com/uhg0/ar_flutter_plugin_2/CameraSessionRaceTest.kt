package com.uhg0.ar_flutter_plugin_2

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CameraSessionRaceTest {
    private fun frame(cls: String, method: String) = StackTraceElement(cls, method, "Source.java", 1)

    private fun <T : Throwable> T.thrownAt(vararg frames: StackTraceElement): T =
        apply { stackTrace = arrayOf(*frames) }

    private val stopRepeatingOnClosedSession = arrayOf(
        frame("android.hardware.camera2.impl.CameraCaptureSessionImpl", "checkNotClosed"),
        frame("android.hardware.camera2.impl.CameraCaptureSessionImpl", "stopRepeating"),
        frame("kotlinx.coroutines.DispatchedTask", "run"),
    )

    private fun reportedRace() =
        IllegalStateException("Session has been closed; further changes are illegal.")
            .thrownAt(*stopRepeatingOnClosedSession)

    @Test
    fun `the race from the Dec 2025 report matches`() {
        assertTrue(CameraSessionRace.matches(reportedRace()))
    }

    @Test
    fun `the same race against a closed camera device matches`() {
        val e = IllegalStateException("CameraDevice was already closed").thrownAt(
            frame("android.hardware.camera2.impl.CameraDeviceImpl", "checkIfCameraClosedOrInError"),
            frame("android.hardware.camera2.impl.CameraDeviceImpl", "stopRepeating"),
        )
        assertTrue(CameraSessionRace.matches(e))
    }

    @Test
    fun `the race wrapped as a cause matches`() {
        val wrapped = RuntimeException("worker failed", reportedRace())
            .thrownAt(frame("kotlinx.coroutines.DispatchedTask", "run"))
        assertTrue(CameraSessionRace.matches(wrapped))
    }

    @Test
    fun `an app exception that only mentions the camera does not match`() {
        val e = IllegalStateException("camera session closed")
            .thrownAt(frame("com.virtualdom.app.ArScreen", "onPause"))
        assertFalse(CameraSessionRace.matches(e))
    }

    @Test
    fun `another exception type thrown inside camera2 does not match`() {
        assertFalse(CameraSessionRace.matches(NullPointerException().thrownAt(*stopRepeatingOnClosedSession)))
    }

    @Test
    fun `a camera2 failure other than the closed checks does not match`() {
        val e = IllegalStateException("Surface was abandoned").thrownAt(
            frame("android.hardware.camera2.impl.CameraDeviceImpl", "createCaptureSessionInternal"),
        )
        assertFalse(CameraSessionRace.matches(e))
    }
}
