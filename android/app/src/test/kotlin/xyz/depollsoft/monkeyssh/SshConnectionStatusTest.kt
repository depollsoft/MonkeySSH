package xyz.depollsoft.monkeyssh

import org.junit.Assert.assertEquals
import org.junit.Test

class SshConnectionStatusTest {
    @Test
    fun waitingPrecedesWorkAndIdleFallsBackToConnectionStatus() {
        val idle = SshConnectionService.ConnectionStatus(2, 1)
        val busy = idle.copy(workingCount = 2)
        assertEquals("", idle.workSummary)
        assertEquals("2 working", busy.workSummary)
        assertEquals("1 waiting on you", idle.copy(waitingCount = 1).workSummary)
        assertEquals("1 waiting on you · 2 working", busy.copy(waitingCount = 1).workSummary)
    }
}
