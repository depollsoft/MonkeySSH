package xyz.depollsoft.monkeyssh

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.provider.OpenableColumns
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

internal const val SHARE_FILE_LIMIT = 10 * 1024 * 1024
private const val SHARE_TEXT_LIMIT = 64 * 1024
private const val LIFETIME_MS = 60 * 60 * 1000L
private const val READ_TIMEOUT_MS = 30_000L

// Never trust a provider's reported length, including "unknown".
internal fun InputStream.readShare(
    limit: Int = SHARE_FILE_LIMIT,
    limitMessage: String = "Shared content exceeds ${limit / 1024} KB limit",
): ByteArray {
    val output = ByteArrayOutputStream()
    val buffer = ByteArray(32 * 1024)
    while (true) {
        check(!Thread.currentThread().isInterrupted)
        val count = read(buffer)
        if (count == -1) break
        check(count > 0)
        require(count <= limit - output.size()) { limitMessage }
        output.write(buffer, 0, count)
    }
    return output.toByteArray()
}

internal fun isNewShare(action: String?, flags: Int): Boolean =
    action == Intent.ACTION_SEND && flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0

internal fun acceptsShareGrant(flags: Int, stream: String, clip: String?, data: String?): Boolean =
    flags and Intent.FLAG_GRANT_READ_URI_PERMISSION != 0 &&
        (clip == stream || (clip == null && data == stream))

// Metadata queries are optional even when the granted stream is readable.
internal fun shareMetadata(lookup: () -> String?): String? = try {
    lookup()?.takeIf { it.isNotBlank() }
} catch (error: android.os.OperationCanceledException) {
    throw error
} catch (_: Exception) {
    null
}

// A generic content provider type must not erase a video SEND type.
// In particular, extensionless EBML can otherwise be mistaken for audio.
internal fun shareMimeType(provider: String?, intent: String?): String {
    val supplied = intent?.trim()?.takeIf { it.isNotEmpty() }
    val resolved = provider?.trim()?.takeIf { it.isNotEmpty() }
    val generic = resolved?.substringBefore(';')?.trim()?.lowercase() in
        setOf("application/octet-stream", "*/*", "application/*")
    val type = when {
        resolved?.startsWith("video/", ignoreCase = true) == true -> resolved
        supplied?.startsWith("video/", ignoreCase = true) == true -> supplied
        generic -> supplied ?: resolved
        else -> resolved ?: supplied
    }
    return type?.take(127).orEmpty()
}

internal fun shareFileName(label: String?): String =
    label?.trim()?.replace(':', '_')?.takeIf {
        it.isNotEmpty() && it.length <= 255 && it.toByteArray().size <= 255
    } ?: "attachment"

/** Main-thread inbox. A timed-out read cannot publish late or occupy a queue slot. */
internal class ShareQueue(private val now: () -> Long) {
    internal class Entry(val started: Long) {
        var payload: Map<String, Any>? = null
    }
    private val entries = mutableListOf<Entry>()
    private var overflow = false

    fun prune() {
        entries.removeAll { now() - it.started >= LIFETIME_MS }
    }

    fun reserve(): Entry? {
        prune()
        if (entries.size >= 2) {
            overflow = true
            return null
        }
        return Entry(now()).also { entries.add(it) }
    }

    fun complete(entry: Entry, payload: Map<String, Any>): Boolean {
        if (entry !in entries || entry.payload != null) return false
        if (now() - entry.started >= READ_TIMEOUT_MS) return timeout(entry)
        entry.payload = payload
        return true
    }

    fun timeout(entry: Entry): Boolean {
        if (entry.payload != null || !entries.remove(entry)) return false
        overflow = true
        return true
    }

    fun take(): Map<String, Any>? {
        prune()
        // A slow provider must not hold up an unrelated text share.
        val ready = entries.firstOrNull { it.payload != null }
        if (ready != null) {
            entries.remove(ready)
            return ready.payload!! + ("remainingMs" to LIFETIME_MS - (now() - ready.started))
        }
        if (!overflow) return null
        overflow = false
        return emptyMap()
    }
}

// A provider can ignore cancellation. Bound both the thread count and queued work.
private fun boundedWorkers() = ThreadPoolExecutor(
    0, 2, 30, TimeUnit.SECONDS, SynchronousQueue()
)

/** Lives with the cached engine. No disk copy, persistent grant or URI crosses into Dart. */
internal class IncomingShares(private val context: Context) {
    private val main = Handler(Looper.getMainLooper())
    private val workers = boundedWorkers()
    private val cleanup = boundedWorkers()
    private val queue = ShareQueue(SystemClock::elapsedRealtime)
    private lateinit var channel: MethodChannel

    fun attach(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, "xyz.depollsoft.monkeyssh/incoming_share")
        channel.setMethodCallHandler { call, result ->
            if (call.method == "take") result.success(queue.take()) else result.notImplemented()
        }
    }

    private fun complete(entry: ShareQueue.Entry, payload: Map<String, Any>) {
        if (queue.complete(entry, payload)) channel.invokeMethod("available", null)
    }

    @Suppress("DEPRECATION")
    fun capture(intent: Intent?) {
        if (intent == null || !isNewShare(intent.action, intent.flags)) return
        val entry = queue.reserve() ?: return
        main.postDelayed(queue::prune, LIFETIME_MS)
        try {
            val clip = intent.clipData
            require(clip == null || clip.itemCount == 1)
            val item = clip?.getItemAt(0)
            val uri = intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM) ?: item?.uri
            val text = (intent.getCharSequenceExtra(Intent.EXTRA_TEXT) ?: item?.text)?.toString()
            val share = mutableMapOf<String, Any>()
            if (!text.isNullOrBlank()) {
                require(text.length <= SHARE_TEXT_LIMIT && text.toByteArray().size <= SHARE_TEXT_LIMIT)
                share["text"] = text
            }
            if (uri == null) {
                complete(entry, share)
                return
            }
            // Android grants access to data/ClipData, not arbitrary extras.
            require(acceptsShareGrant(intent.flags, uri.toString(), item?.uri?.toString(), intent.dataString))
            val read = FileRead()
            val mimeType = intent.type
            val task = workers.submit {
                val payload = try {
                    read.load(uri, mimeType, share)
                } catch (_: Exception) {
                    // Never surface provider messages, names or paths in errors.
                    emptyMap()
                }
                main.post {
                    main.removeCallbacksAndMessages(read)
                    complete(entry, payload)
                }
            }
            main.postAtTime({
                task.cancel(true)
                if (queue.timeout(entry)) channel.invokeMethod("available", null)
                try {
                    // Cancellation itself can synchronously call a remote provider.
                    cleanup.execute(read::cancel)
                } catch (_: RejectedExecutionException) {
                    // Both cleanup threads are already blocked. No late result is accepted.
                }
            }, read, SystemClock.uptimeMillis() + READ_TIMEOUT_MS)
        } catch (_: Exception) {
            complete(entry, emptyMap())
        }
    }

    private inner class FileRead {
        private val signal = CancellationSignal()
        @Volatile private var stream: InputStream? = null

        fun cancel() {
            try {
                stream?.close()
            } catch (_: Exception) {
                // Cancellation may race a normal close.
            } finally {
                signal.cancel()
            }
        }

        @Suppress("DEPRECATION")
        fun load(uri: Uri, type: String?, share: MutableMap<String, Any>): Map<String, Any> {
            // Check all of our providers, including those contributed by plugins.
            val authority = requireNotNull(uri.authority)
            require(uri.scheme == "content" && !authority.contains('@'))
            require(authority != "${context.packageName}.provider")
            val provider = context.packageManager.resolveContentProvider(authority, 0)
            require(provider != null && provider.packageName != context.packageName &&
                provider.applicationInfo.uid != Process.myUid())
            require(context.checkUriPermission(
                uri, Process.myPid(), Process.myUid(), Intent.FLAG_GRANT_READ_URI_PERMISSION
            ) == PackageManager.PERMISSION_GRANTED)
            val resolver = context.contentResolver
            val name = shareMetadata {
                resolver.query(
                    uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null, signal
                )?.use {
                    if (it.moveToFirst() && it.columnCount > 0) it.getString(0) else null
                }
            }
            signal.throwIfCanceled()
            share["name"] = shareFileName(name)
            share["mime"] = shareMimeType(shareMetadata { resolver.getType(uri) }, type)
            signal.throwIfCanceled()
            val descriptor = requireNotNull(resolver.openAssetFileDescriptor(uri, "r", signal))
            share["bytes"] = descriptor.use {
                it.createInputStream().use { input ->
                    stream = input
                    signal.throwIfCanceled()
                    input.readShare()
                }
            }
            return share
        }
    }
}
