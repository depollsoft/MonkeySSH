package xyz.depollsoft.monkeyssh

import android.app.AlarmManager
import android.app.ForegroundServiceStartNotAllowedException
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.TrafficStats
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationCompat.BigTextStyle
import androidx.core.content.ContextCompat
import java.util.concurrent.Executors

/**
 * Shows a persistent notification and keeps connections alive while an SSH
 * session is active while the app is backgrounded.
 *
 * The phone may sleep in between. Data from a host wakes it, and an alarm
 * wakes it every few minutes to check the connections, which also keeps
 * routers from forgetting them. A wake lock is held only for those checks and
 * while a file transfer is moving: one held throughout would keep the
 * processor from sleeping for hours.
 *
 * startForeground must be the first thing onStartCommand does, even for stop
 * intents or revoked notification permission. Optional work follows promotion.
 */
class SshConnectionService : Service() {
    data class ConnectionStatus(
        val connectionCount: Int,
        val connectedCount: Int,
        val workingCount: Int = 0,
        val waitingCount: Int = 0,
    ) {
        val workSummary: String
            get() = listOfNotNull(
                if (waitingCount > 0) "$waitingCount waiting on you" else null,
                if (workingCount > 0) "$workingCount working" else null,
            ).joinToString(" · ")
    }

    companion object {
        private const val TAG = "SshConnectionService"
        // Leave five minutes for scheduling delays before Android 15's six-hour
        // dataSync limit. The platform timeout still covers a shorter budget.
        private const val DATA_SYNC_STOP_DELAY_MS = (6 * 60 - 5) * 60 * 1000L
        const val CHANNEL_ID = "ssh_connection"
        const val NOTIFICATION_ID = 1

        private const val ACTION_SYNC = "xyz.depollsoft.monkeyssh.action.SYNC"
        private const val ACTION_RESHOW_NOTIFICATION =
            "xyz.depollsoft.monkeyssh.action.RESHOW_NOTIFICATION"
        private const val ACTION_STOP = "xyz.depollsoft.monkeyssh.action.STOP"
        private const val ACTION_CHECK_CONNECTIONS =
            "xyz.depollsoft.monkeyssh.action.CHECK_CONNECTIONS"

        // Android may deliver the alarm up to 75% later, and about every nine
        // minutes in Doze.
        private const val CONNECTION_CHECK_INTERVAL_MS = 4 * 60 * 1000L

        // Room for the three ten-second probes it takes to give up a
        // connection. An answer ends the check within a round trip.
        private const val CONNECTION_CHECK_TIMEOUT_MS = 35 * 1000L
        private const val WAKE_LOCK_TIMEOUT_MS = 45 * 1000L

        // More than TRANSFER_MIN_BYTES within a window is a file transfer or
        // similar; a busy terminal stays well below.
        private const val TRANSFER_WINDOW_MS = 15 * 1000L
        private const val TRANSFER_MIN_BYTES = 256 * 1024L

        private var latestStatus: ConnectionStatus? = null
        private var isAppForeground = true

        // All lifecycle and method-channel state is confined to the main thread.
        private val mainHandler = Handler(Looper.getMainLooper())
        private var startRequested = false
        private var instance: SshConnectionService? = null
        private val notificationExecutor = Executors.newSingleThreadExecutor()
        private var isActivityVisible = false

        private fun onMain(action: () -> Unit) {
            if (Looper.myLooper() == Looper.getMainLooper()) {
                action()
            } else {
                mainHandler.post { action() }
            }
        }

        fun setActivityVisible(visible: Boolean) = onMain {
            isActivityVisible = visible
        }

        fun updateStatus(
            context: Context,
            status: ConnectionStatus,
        ) = onMain {
            latestStatus = status
            syncServiceState(context)
        }

        fun setForegroundState(
            context: Context,
            isForeground: Boolean,
        ) = onMain {
            isAppForeground = isForeground
            syncServiceState(context)
        }

        fun refresh(context: Context) = onMain {
            syncServiceState(context)
        }

        fun hasActiveConnections(): Boolean = (latestStatus?.connectionCount ?: 0) > 0

        fun stop(context: Context) = onMain {
            latestStatus = null
            stopServiceUnlessStarting(context)
        }

        /** The status to present, or null when the service must not run. */
        private fun presentableStatus(context: Context): ConnectionStatus? {
            val status = latestStatus ?: return null
            if (status.connectionCount <= 0 || isAppForeground) {
                return null
            }
            return status.takeIf { hasNotificationPermission(context) }
        }

        private fun syncServiceState(context: Context) {
            val status = presentableStatus(context)
            if (status == null) {
                stopServiceUnlessStarting(context)
                return
            }

            instance?.let {
                it.refreshPresentation()
                return
            }
            if (startRequested) return
            // Dart may deliver a status update long after onStop. Start during
            // the native onPause transition instead, while the activity is visible.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && !isActivityVisible) {
                Log.w(TAG, "SSH foreground service start skipped: activity not visible")
                return
            }
            val intent = Intent(context, SshConnectionService::class.java).apply {
                action = ACTION_SYNC
            }
            try {
                // A visible activity can start an ordinary service. Promote it
                // immediately on delivery, without starting a foreground-service
                // deadline while the activity is still pausing on the same looper.
                val started = if (isActivityVisible) {
                    context.startService(intent)
                } else {
                    // Only pre-Android 12 devices can reach this background path.
                    ContextCompat.startForegroundService(context, intent)
                }
                startRequested = started != null
            } catch (error: IllegalStateException) {
                // ForegroundServiceStartNotAllowedException is an IllegalStateException.
                // Android is authoritative if visibility changes during the request.
                startRequested = false
                Log.w(TAG, "SSH foreground service start skipped: ${error.javaClass.simpleName}")
            } catch (error: SecurityException) {
                startRequested = false
                Log.w(TAG, "SSH foreground service start denied")
            }
        }

        private fun stopServiceUnlessStarting(context: Context) {
            instance?.let {
                it.stopImmediately()
                return
            }
            // A queued first start must promote before it observes the stop state.
            if (!startRequested) {
                context.stopService(Intent(context, SshConnectionService::class.java))
            }
        }

        private fun hasNotificationPermission(context: Context): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                return true
            }
            return ContextCompat.checkSelfPermission(
                context,
                android.Manifest.permission.POST_NOTIFICATIONS,
            ) == android.content.pm.PackageManager.PERMISSION_GRANTED
        }
    }

    private val startedAt = SystemClock.elapsedRealtime()
    private var isPresenting = false
    private var isKeepingAlive = false
    private var isCheckingConnections = false
    private var transferWindowStartBytes: Long? = null
    private var lastCheckBytes = 0L
    private val wakeLock by lazy {
        (getSystemService(Context.POWER_SERVICE) as PowerManager)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "monkeyssh:ssh_background")
            .apply { setReferenceCounted(false) }
    }
    private val connectionCheckReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = checkConnections()
    }
    private val connectionCheckTimeout = Runnable { finishConnectionCheck() }
    private val transferWindowEnd = Runnable { endTransferWindow() }

    private lateinit var startupNotification: Notification
    private var lastPresentedStatus: ConnectionStatus? = null
    private var presentationGeneration = 0
    private val stopBeforeTimeout = Runnable {
        if (instance === this) stopAfterForegroundServiceTimeout()
    }

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
        // No package lookup, PendingIntent binder calls, or Flutter startup on
        // the promotion path. Keep a valid notification if rich rendering fails.
        startupNotification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification_monkey)
            .setContentTitle("Keeping SSH connections alive")
            .setOngoing(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .build()
        if (promoteImmediately()) {
            Companion.instance = this
            // Notification refreshes must not restart the dataSync budget.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM) {
                mainHandler.postDelayed(stopBeforeTimeout, DATA_SYNC_STOP_DELAY_MS)
            }
        }
    }

    private fun promoteImmediately(): Boolean {
        return try {
            startForeground(NOTIFICATION_ID, startupNotification)
            isPresenting = true
            true
        } catch (error: RuntimeException) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                error is ForegroundServiceStartNotAllowedException
            ) {
                Log.w(TAG, "SSH foreground promotion denied by background restrictions")
                stopImmediately()
                false
            } else {
                throw error
            }
        }
    }

    override fun onStartCommand(
        intent: Intent?,
        flags: Int,
        startId: Int,
    ): Int {
        if (!promoteImmediately()) {
            Companion.startRequested = false
            return START_NOT_STICKY
        }
        Companion.instance = this
        lastPresentedStatus = null
        Companion.startRequested = false
        if (intent?.action == ACTION_STOP) {
            Companion.latestStatus = null
        }
        if (intent?.action == ACTION_RESHOW_NOTIFICATION) {
            Log.d(TAG, "Re-showing SSH foreground notification after dismissal")
        }

        // Companion state is newer than the queued intent. A connection can
        // close while Android is still delivering ACTION_SYNC.
        refreshPresentation()
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        SshServiceChannelHandler.notifyExplicitAppClose()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(stopBeforeTimeout)
        if (Companion.instance === this) Companion.instance = null
        hidePresentation()
        super.onDestroy()
    }

    override fun onTimeout(startId: Int) {
        Log.w(TAG, "SSH foreground service timed out; stopping foreground service")
        stopAfterForegroundServiceTimeout()
    }

    override fun onTimeout(
        startId: Int,
        fgsType: Int,
    ) {
        Log.w(
            TAG,
            "SSH foreground service type timed out; stopping foreground service",
        )
        stopAfterForegroundServiceTimeout()
    }

    private fun stopAfterForegroundServiceTimeout() {
        Companion.latestStatus = null
        stopImmediately()
    }

    private fun stopImmediately() {
        // Remove foreground state and stop before wake-lock cleanup or any Dart work.
        stopForeground(STOP_FOREGROUND_REMOVE)
        isPresenting = false
        if (Companion.instance === this) Companion.instance = null
        stopSelf()
        hidePresentation()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun refreshPresentation() {
        val status = Companion.presentableStatus(this)
        if (status == null) {
            stopImmediately()
            return
        }

        // Status originates in the existing Dart engine. Never initialize an
        // engine or register plugins while handling service lifecycle callbacks.
        if (lastPresentedStatus != status) {
            lastPresentedStatus = status
            val generation = ++presentationGeneration
            notificationExecutor.execute {
                val notification = try {
                    buildNotification(status)
                } catch (error: RuntimeException) {
                    // Presentation is optional; keep the valid startup notification.
                    Log.w(TAG, "SSH notification rendering failed: ${error.javaClass.simpleName}")
                    startupNotification
                }
                mainHandler.post {
                    // A slow notification build must not resurrect a stopped service.
                    if (instance === this && isPresenting && presentationGeneration == generation) {
                        getSystemService(NotificationManager::class.java)
                            .notify(NOTIFICATION_ID, notification)
                    }
                }
            }
        }

        startKeepingAlive()
    }

    private fun startKeepingAlive() {
        if (isKeepingAlive) return
        isKeepingAlive = true
        ContextCompat.registerReceiver(
            this,
            connectionCheckReceiver,
            IntentFilter(ACTION_CHECK_CONNECTIONS),
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        scheduleConnectionCheck()
        // A transfer may have been running when the user left the app.
        lastCheckBytes = transferredBytes()
        beginTransferWindow()
    }

    private fun stopKeepingAlive() {
        if (isKeepingAlive) {
            isKeepingAlive = false
            unregisterReceiver(connectionCheckReceiver)
            getSystemService(AlarmManager::class.java).cancel(connectionCheckIntent())
        }
        mainHandler.removeCallbacks(connectionCheckTimeout)
        mainHandler.removeCallbacks(transferWindowEnd)
        isCheckingConnections = false
        transferWindowStartBytes = null
        releaseWakeLockIfIdle()
    }

    // The receiver only exists while the service runs, so a late alarm cannot
    // start the app.
    private fun connectionCheckIntent(): PendingIntent = PendingIntent.getBroadcast(
        this,
        2,
        Intent(ACTION_CHECK_CONNECTIONS).setPackage(packageName),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    private fun scheduleConnectionCheck() {
        getSystemService(AlarmManager::class.java).setAndAllowWhileIdle(
            AlarmManager.ELAPSED_REALTIME_WAKEUP,
            SystemClock.elapsedRealtime() + CONNECTION_CHECK_INTERVAL_MS,
            connectionCheckIntent(),
        )
    }

    private fun checkConnections() {
        if (!isKeepingAlive) return
        // The handler's clock stands still while the phone sleeps.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM &&
            SystemClock.elapsedRealtime() - startedAt >= DATA_SYNC_STOP_DELAY_MS
        ) {
            stopBeforeTimeout.run()
            return
        }
        scheduleConnectionCheck()
        isCheckingConnections = true
        holdWakeLock()
        mainHandler.removeCallbacks(connectionCheckTimeout)
        mainHandler.postDelayed(connectionCheckTimeout, CONNECTION_CHECK_TIMEOUT_MS)
        SshServiceChannelHandler.checkConnections { finishConnectionCheck() }
        // A transfer may also start or resume while the phone sleeps.
        val bytes = transferredBytes()
        val windows = CONNECTION_CHECK_INTERVAL_MS / TRANSFER_WINDOW_MS
        if (transferWindowStartBytes == null &&
            bytes - lastCheckBytes >= TRANSFER_MIN_BYTES * windows
        ) {
            beginTransferWindow()
        }
        lastCheckBytes = bytes
    }

    private fun finishConnectionCheck() {
        mainHandler.removeCallbacks(connectionCheckTimeout)
        isCheckingConnections = false
        releaseWakeLockIfIdle()
    }

    /** Watches the traffic of one window; a transfer extends the wake lock. */
    private fun beginTransferWindow() {
        transferWindowStartBytes = transferredBytes()
        holdWakeLock()
        mainHandler.removeCallbacks(transferWindowEnd)
        mainHandler.postDelayed(transferWindowEnd, TRANSFER_WINDOW_MS)
    }

    private fun endTransferWindow() {
        val start = transferWindowStartBytes ?: return
        transferWindowStartBytes = null
        if (transferredBytes() - start >= TRANSFER_MIN_BYTES) {
            beginTransferWindow()
        } else {
            releaseWakeLockIfIdle()
        }
    }

    private fun transferredBytes(): Long {
        val uid = Process.myUid()
        return TrafficStats.getUidRxBytes(uid) + TrafficStats.getUidTxBytes(uid)
    }

    // The timeout only guards against a missed release.
    private fun holdWakeLock() = wakeLock.acquire(WAKE_LOCK_TIMEOUT_MS)

    private fun releaseWakeLockIfIdle() {
        if (!isCheckingConnections && transferWindowStartBytes == null && wakeLock.isHeld) {
            wakeLock.release()
        }
    }

    private fun buildNotification(status: ConnectionStatus): Notification {
        val tapIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val tapPendingIntent = PendingIntent.getActivity(
            this,
            0,
            tapIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val reShowNotificationIntent =
            PendingIntent.getService(
                this,
                1,
                Intent(this, SshConnectionService::class.java).apply {
                    action = ACTION_RESHOW_NOTIFICATION
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

        val title =
            if (status.connectionCount == 1) {
                "1 active SSH connection"
            } else {
                "${status.connectionCount} active SSH connections"
            }
        val summary =
            if (status.connectedCount == status.connectionCount) {
                "All sessions connected"
            } else {
                "${status.connectedCount}/${status.connectionCount} connected"
            }
        val work = status.workSummary
        val detailText = work.ifEmpty { "Keeping SSH connections alive in the background" }

        val notification =
            NotificationCompat
                .Builder(this, CHANNEL_ID)
                .setContentTitle(title)
                .setContentText(work.ifEmpty { summary })
                .setSmallIcon(R.drawable.ic_notification_monkey)
                .setOngoing(true)
                .setAutoCancel(false)
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setCategory(NotificationCompat.CATEGORY_SERVICE)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setContentIntent(tapPendingIntent)
                .setDeleteIntent(reShowNotificationIntent)
                .setSubText(summary)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
                .setStyle(
                    BigTextStyle()
                        .bigText(detailText)
                        .setSummaryText(summary),
                ).build()

        notification.flags =
            notification.flags or Notification.FLAG_ONGOING_EVENT or Notification.FLAG_NO_CLEAR
        return notification
    }

    private fun hidePresentation() {
        if (isPresenting) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            isPresenting = false
        }
        lastPresentedStatus = null
        presentationGeneration++
        stopKeepingAlive()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return
        }
        val channel =
            NotificationChannel(
                CHANNEL_ID,
                "SSH Connection",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "Shows when SSH sessions stay alive in the background"
                setShowBadge(false)
            }
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(channel)
    }
}
