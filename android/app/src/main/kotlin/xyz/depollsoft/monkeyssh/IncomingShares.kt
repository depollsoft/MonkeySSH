package xyz.depollsoft.monkeyssh

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.provider.OpenableColumns
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.util.concurrent.Executors

internal const val SHARE_FILE_LIMIT = 10 * 1024 * 1024
private const val SHARE_TEXT_LIMIT = 64 * 1024
private const val LIFETIME_MS = 60 * 60 * 1000L

// Never trust a provider's reported length, including "unknown".
internal fun InputStream.readShare(limit: Int = SHARE_FILE_LIMIT): ByteArray {
    val output = ByteArrayOutputStream()
    val buffer = ByteArray(32 * 1024)
    while (true) {
        val count = read(buffer)
        if (count == -1) break
        require(count > 0 && count <= limit - output.size())
        output.write(buffer, 0, count)
    }
    return output.toByteArray()
}

internal fun isNewShare(action: String?, flags: Int): Boolean =
    action == Intent.ACTION_SEND && flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0

/** Lives with the cached engine. No disk copy, persistent grant or URI crosses into Dart. */
internal class IncomingShares(private val context: Context) {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private lateinit var channel: MethodChannel
    private class Entry(val payload: Map<String, Any>, val expires: Long)
    private val pending = ArrayDeque<Entry>()
    private var reading = 0
    private var overflow = false

    fun attach(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, "xyz.depollsoft.monkeyssh/incoming_share")
        channel.setMethodCallHandler { call, result ->
            if (call.method != "take") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            prune()
            val entry = pending.removeFirstOrNull()
            if (entry == null && overflow) {
                overflow = false
                result.success(emptyMap<String, Any>())
            } else {
                result.success(entry?.payload)
            }
        }
    }

    private fun prune() {
        pending.removeAll { it.expires <= System.currentTimeMillis() }
    }

    fun capture(intent: Intent?) {
        if (intent == null || !isNewShare(intent.action, intent.flags)) return
        prune()
        if (pending.size + reading >= 2) {
            overflow = true
            return
        }
        reading++
        val expires = System.currentTimeMillis() + LIFETIME_MS
        worker.execute {
            val payload = try {
                read(intent)
            } catch (_: Exception) {
                // Never surface provider messages, names or paths in errors.
                emptyMap()
            }
            main.post {
                reading--
                pending.addLast(Entry(payload, expires))
                // Capture only the handler, not the bytes, in the expiry callback.
                main.postDelayed(::prune, (expires - System.currentTimeMillis()).coerceAtLeast(0))
                channel.invokeMethod("available", null)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun read(intent: Intent): Map<String, Any> {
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
        if (uri != null) {
            // Require a grant to this URI, never spend the app's own read privileges.
            require(uri.scheme == "content" && uri.authority?.contains('@') == false)
            require(uri.authority != "${context.packageName}.provider")
            require(context.checkUriPermission(
                uri, Process.myPid(), Process.myUid(), Intent.FLAG_GRANT_READ_URI_PERMISSION
            ) == PackageManager.PERMISSION_GRANTED)
            val resolver = context.contentResolver
            val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst() && it.columnCount > 0) it.getString(0) else null
            }
            share["name"] = name?.takeIf { it.length <= 255 } ?: "attachment"
            share["mime"] = (resolver.getType(uri) ?: intent.type)?.take(127) ?: ""
            share["bytes"] = requireNotNull(resolver.openInputStream(uri)).use { it.readShare() }
        }
        return share
    }
}
