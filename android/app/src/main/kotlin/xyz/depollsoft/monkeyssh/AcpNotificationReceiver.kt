package xyz.depollsoft.monkeyssh

import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.annotation.RequiresApi
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject

/** Delivers authenticated actions to the existing SSH engine, never a new isolate. */
class AcpNotificationReceiver : BroadcastReceiver() {
    companion object {
        private const val CHANNEL = "xyz.depollsoft.monkeyssh/acp_notification_actions"
        private const val REPLY = "acp.reply"
        private const val REFERENCE = "acp.request"
        private const val INPUT = "acp.input"
        private var channel: MethodChannel? = null
        private val inFlight = mutableSetOf<String>()

        fun attachToEngine(engine: FlutterEngine, context: Context) {
            channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).apply {
                setMethodCallHandler { call, result ->
                    when (call.method) {
                        "show" -> result.success(
                            Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && show(context, call),
                        )
                        "isDeviceUnlocked" -> result.success(
                            call.arguments in inFlight && unlocked(context),
                        )
                        "remove", "review" -> {
                            val id = call.argument<Int>("id")
                            val reference = call.argument<String>("reference")
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                                id != null && reference != null
                            ) {
                                val manager = context.getSystemService(NotificationManager::class.java)
                                if (current(manager, id, reference) != null) {
                                    update(context, manager, id, reference, remove = call.method == "remove")
                                    result.success(true)
                                    return@setMethodCallHandler
                                }
                            }
                            result.success(false)
                        }
                        else -> result.notImplemented()
                    }
                }
            }
        }

        private fun unlocked(context: Context): Boolean {
            val lock = context.getSystemService(KeyguardManager::class.java) ?: return false
            return !lock.isKeyguardLocked && !lock.isDeviceLocked
        }

        private fun current(manager: NotificationManager, id: Int, reference: String) =
            manager.activeNotifications.firstOrNull {
                it.id == id && it.tag == reference && it.notification.extras.getString(REFERENCE) == reference
            }?.notification

        @RequiresApi(Build.VERSION_CODES.S)
        private fun update(
            context: Context,
            manager: NotificationManager,
            id: Int,
            reference: String,
            remove: Boolean,
        ) {
            val notification = current(manager, id, reference) ?: return
            if (remove) {
                manager.cancel(reference, id)
                return
            }
            // A receiver can't launch an activity. Preserve the exact Open
            // intent without copying reply history back into the shade.
            val open = notification.contentIntent ?: return
            val review = Notification.Builder(context, notification.channelId)
                .setSmallIcon(R.drawable.ic_notification_monkey)
                .setContentTitle(notification.extras.getCharSequence(Notification.EXTRA_TITLE))
                .setContentText("Open the app to review and respond.")
                .setContentIntent(open)
                .setAutoCancel(true)
                .setOnlyAlertOnce(true)
                .setLocalOnly(true)
                .setAllowSystemGeneratedContextualActions(false)
                .addAction(openAction(open))
            review.extras.putString(REFERENCE, reference)
            manager.notify(reference, id, review.build())
        }

        @RequiresApi(Build.VERSION_CODES.S)
        private fun show(context: Context, call: MethodCall): Boolean {
            val id = call.argument<Int>("id") ?: return false
            val payload = call.argument<String>("payload") ?: return false
            val reference = JSONObject(payload).optString("requestRef")
            if (reference.isEmpty()) return false
            // Match the plugin's foreground tap contract. MainActivity may be
            // launched externally, so this path can only ever navigate.
            val openIntent = Intent(context, MainActivity::class.java)
                .setAction("SELECT_NOTIFICATION")
                .setIdentifier(reference)
                .putExtra("notificationId", id)
                .putExtra("payload", payload)
            val open = PendingIntent.getActivity(context, id, openIntent, PendingIntent.FLAG_IMMUTABLE)
            val question = call.argument<String>("question")?.takeIf { unlocked(context) }
            val builder = Notification.Builder(context, call.argument<String>("channel")!!)
                .setSmallIcon(R.drawable.ic_notification_monkey)
                .setContentTitle(call.argument<String>("title"))
                .setContentText(question ?: call.argument<String>("body"))
                .setVisibility(if (question != null) Notification.VISIBILITY_SECRET else Notification.VISIBILITY_PRIVATE)
                .setContentIntent(open)
                .setAutoCancel(true)
                .setOnlyAlertOnce(true)
                .setLocalOnly(true)
                .setAllowSystemGeneratedContextualActions(false)
            if (question != null) builder.setStyle(Notification.BigTextStyle().bigText(question))
            builder.extras.putString(REFERENCE, reference)
            // Notification listeners can read extras. Keep the route inside
            // the explicit intents, and impose a stable order on codec maps.
            val answers = call.argument<Map<String, String>>("answers").orEmpty()
            builder.addAction(openAction(open))
            for (action in listOf(REPLY)) {
                if (question == null) continue
                val label = answers[action] ?: continue
                // Extras are NOT part of PendingIntent identity. A new request
                // in this slot must never retarget an old button to itself.
                val intent = Intent(context, AcpNotificationReceiver::class.java)
                    .setAction(action)
                    .setIdentifier(reference)
                    .putExtra("notificationId", id)
                    .putExtra("payload", payload)
                val mutability = if (action == REPLY) PendingIntent.FLAG_MUTABLE else PendingIntent.FLAG_IMMUTABLE
                val send = PendingIntent.getBroadcast(context, id, intent, mutability or PendingIntent.FLAG_ONE_SHOT)
                val button = Notification.Action.Builder(null, label, send)
                    .setAuthenticationRequired(true)
                    .setAllowGeneratedReplies(false)
                if (action == REPLY) {
                    button.addRemoteInput(RemoteInput.Builder(INPUT).setLabel("Reply").build())
                }
                builder.addAction(button.build())
            }
            context.getSystemService(NotificationManager::class.java).notify(reference, id, builder.build())
            return true
        }

        @RequiresApi(Build.VERSION_CODES.S)
        private fun openAction(open: PendingIntent) =
            Notification.Action.Builder(null, "Review request", open).setAuthenticationRequired(true).build()
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        val reference = intent.identifier ?: return
        val id = intent.getIntExtra("notificationId", -1)
        val manager = context.getSystemService(NotificationManager::class.java)
        if (current(manager, id, reference) == null) return
        val payload = intent.getStringExtra("payload") ?: return
        if (!inFlight.add(reference)) return

        val broadcast = goAsync()
        val handler = Handler(Looper.getMainLooper())
        fun finish(answered: Boolean) {
            if (!inFlight.remove(reference)) return
            handler.removeCallbacksAndMessages(null)
            try {
                update(context, manager, id, reference, remove = answered)
            } finally {
                broadcast.finish()
            }
        }

        val engine = channel
        if (engine == null || !unlocked(context)) {
            finish(false)
            return
        }
        handler.postDelayed({ finish(false) }, 8000)
        val input = if (intent.action == REPLY) {
            RemoteInput.getResultsFromIntent(intent)?.getCharSequence(INPUT)?.toString()
        } else null
        engine.invokeMethod(
            "answer",
            mapOf("id" to id, "payload" to payload, "action" to intent.action, "input" to input),
            object : MethodChannel.Result {
                override fun success(result: Any?) = finish(result == true)
                override fun error(code: String, message: String?, details: Any?) = finish(false)
                override fun notImplemented() = finish(false)
            },
        )
    }
}
