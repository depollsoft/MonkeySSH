package xyz.depollsoft.monkeyssh

import android.content.Intent
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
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
    fun onlyReadsTheGrantedStream() {
        val grant = Intent.FLAG_GRANT_READ_URI_PERMISSION
        val uri = "content://test/1"
        assertTrue(acceptsShareGrant(grant, uri, uri, null))
        assertTrue(acceptsShareGrant(grant, uri, null, uri))
        assertFalse(acceptsShareGrant(0, uri, uri, null))
        assertFalse(acceptsShareGrant(grant, uri, "content://test/2", null))
        assertFalse(acceptsShareGrant(grant, uri, null, null))
    }

    @Test
    fun unreadableMetadataFallsBackWithoutRejectingTheStream() {
        assertEquals("attachment", shareFileName(shareMetadata { throw SecurityException() }))
        val type = shareMetadata { throw UnsupportedOperationException() } ?: "image/png"
        assertEquals("image/png", type)
        assertNull(shareMetadata { "  " })
        assertEquals("image/jpeg", shareMetadata { "image/jpeg" })
    }

    @Test
    fun preservesVideoWhenTheProviderReturnsGenericMetadata() {
        for (provider in listOf(null, "*/*", "application/octet-stream", "audio/weba")) {
            assertEquals("video/webm", shareMimeType(provider, "video/webm"))
        }
        assertEquals("video/mp4", shareMimeType("video/mp4", "application/octet-stream"))
        assertEquals("text/plain", shareMimeType("text/plain", "*/*"))
    }

    @Test
    fun boundsFileNamesInBytes() {
        assertEquals("attachment", shareFileName(""))
        assertEquals("attachment", shareFileName("é".repeat(128)))
        assertEquals("Screen 12_30.png", shareFileName(" Screen 12:30.png "))
    }

    @Test
    fun stalledReadDoesNotBlockTextOrPublishAfterTimeout() {
        var time = 0L
        val queue = ShareQueue { time }
        val stalled = requireNotNull(queue.reserve())
        val text = requireNotNull(queue.reserve())
        assertTrue(queue.complete(text, mapOf("text" to "next")))
        assertEquals("next", queue.take()?.get("text"))
        time += 30_000
        assertTrue(queue.timeout(stalled))
        assertFalse(queue.complete(stalled, mapOf("text" to "late")))
        assertTrue(queue.take()!!.isEmpty())
        assertNull(queue.take())
        requireNotNull(queue.reserve())
        requireNotNull(queue.reserve())
        assertNull(queue.reserve())
    }

    @Test
    fun expiryFollowsCaptureAndIsNotResetOnTake() {
        var time = 0L
        val queue = ShareQueue { time }
        repeat(2) {
            queue.complete(requireNotNull(queue.reserve()), mapOf("text" to "test"))
        }
        time = 3_599_000
        assertEquals(1000L, queue.take()?.get("remainingMs"))
        time += 1000
        assertNull(queue.take())
    }

    @Test
    fun streamLimitIncludesEveryChunk() {
        val data = ByteArray(65537) { it.toByte() }
        assertArrayEquals(data, data.inputStream().readShare(data.size))
        val error = assertThrows(IllegalArgumentException::class.java) {
            data.inputStream().readShare(data.size - 1, "too big")
        }
        assertEquals("too big", error.message)
    }
}
