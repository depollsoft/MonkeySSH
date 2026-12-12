package xyz.depollsoft.monkeyssh

import android.content.Intent
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class IncomingSharesTest {
    @Test
    fun freshSendOnly() {
        assertTrue(isNewShare(Intent.ACTION_SEND, 0))
        assertTrue(isNewShare(Intent.ACTION_SEND, Intent.FLAG_GRANT_READ_URI_PERMISSION))
        assertFalse(isNewShare(Intent.ACTION_SEND, Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY))
        assertFalse(isNewShare(Intent.ACTION_SEND_MULTIPLE, 0))
        assertFalse(isNewShare(Intent.ACTION_VIEW, 0))
    }

    @Test
    fun streamLimitIncludesEveryChunk() {
        val data = ByteArray(65537) { it.toByte() }
        assertArrayEquals(data, data.inputStream().readShare(data.size))
        assertThrows(IllegalArgumentException::class.java) {
            data.inputStream().readShare(data.size - 1)
        }
    }
}
