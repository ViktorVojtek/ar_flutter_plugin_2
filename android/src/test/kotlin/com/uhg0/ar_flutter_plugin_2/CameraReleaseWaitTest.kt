package com.uhg0.ar_flutter_plugin_2

import org.junit.Assert.assertEquals
import org.junit.Test

class CameraReleaseWaitTest {
    @Test
    fun `the first AR view of a process does not wait`() {
        assertEquals(0, CameraReleaseWait.millis(null))
    }

    @Test
    fun `an open long after the last destroy does not wait`() {
        assertEquals(0, CameraReleaseWait.millis(1_000))
        assertEquals(0, CameraReleaseWait.millis(18_000))
    }

    @Test
    fun `an open right after a destroy waits as long as it used to`() {
        assertEquals(300, CameraReleaseWait.millis(0))
        assertEquals(300, CameraReleaseWait.millis(700))
    }

    @Test
    fun `an open late in the window waits for the rest of it`() {
        assertEquals(150, CameraReleaseWait.millis(850))
        assertEquals(1, CameraReleaseWait.millis(999))
    }

    @Test
    fun `a clock that went backwards waits the full time`() {
        assertEquals(300, CameraReleaseWait.millis(-5))
    }
}
