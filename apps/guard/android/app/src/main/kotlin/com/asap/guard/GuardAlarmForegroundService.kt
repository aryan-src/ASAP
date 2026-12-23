package com.asap.guard

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.media.ToneGenerator
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import org.json.JSONObject

/**
 * Native foreground service driving locked-screen full-screen SOS alerts for
 * ASAP Guard on AudioAttributes.USAGE_ALARM (STREAM_ALARM) + vibration.
 *
 * Ring cadence (Decision 3):
 * - Initial continuous ring up to 5 minutes (300s)
 * - Then re-ring for 30 seconds every 2 minutes until a stop condition or 30 minutes total
 * - At timeout/silence, audio stops while the ongoing notification and persistent
 *   unacknowledged state remain visible until acknowledged, resolved, or cancelled.
 */
class GuardAlarmForegroundService : Service() {

    private var mediaPlayer: MediaPlayer? = null
    private var toneGenerator: ToneGenerator? = null
    private var toneHandler: Handler? = null
    private var toneRunnable: Runnable? = null

    private var cadenceHandler: Handler? = null
    private var partialWakeLock: PowerManager.WakeLock? = null
    private var screenWakeLock: PowerManager.WakeLock? = null

    private var vibrator: Vibrator? = null
    private var currentIncidentId: String? = null
    private var currentStartedAtMs: Long = 0L

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START_ALARM -> {
                if (!isGuardLoggedIn(applicationContext)) {
                    Log.i(TAG, "Ignoring ASAP_SOS alarm because guard_logged_in=false")
                    stopSelf()
                    return START_NOT_STICKY
                }
                val payload = extractPayload(intent)
                handleStartAlarm(payload)
                return START_STICKY
            }

            ACTION_SILENCE_ALARM -> {
                handleSilenceAlarm()
                return START_STICKY
            }

            ACTION_STOP_ALARM -> {
                val targetId = intent.getStringExtra(EXTRA_INCIDENT_ID)
                val reason = intent.getStringExtra(EXTRA_STOP_REASON) ?: "stopped"
                handleStopAlarm(targetId, reason)
                return START_NOT_STICKY
            }

            else -> {
                val existing = getActiveAlarmState(applicationContext)
                if (existing == null || !isGuardLoggedIn(applicationContext)) {
                    stopSelf()
                    return START_NOT_STICKY
                }
                return START_STICKY
            }
        }
    }

    private fun handleStartAlarm(payload: Map<String, String>) {
        val incidentId = payload["incident_id"] ?: return
        ensureAlarmChannel(applicationContext)
        ensureCancelledChannel(applicationContext)

        val existing = getActiveAlarmState(applicationContext)
        if (existing != null && existing["incident_id"] == incidentId) {
            val notification = buildAlarmNotification(
                payload = payload,
                silenced = existing["silenced"] == "true",
                timedOut = existing["timed_out"] == "true",
            )
            startAsForeground(notification)
            onAlarmStateChangedListener?.invoke(
                payload + mapOf(
                    "silenced" to (existing["silenced"] ?: "false"),
                    "timed_out" to (existing["timed_out"] ?: "false"),
                    "ring_phase" to (existing["ring_phase"] ?: "initial_ring"),
                )
            )
            return
        }

        cancelCadenceTimers()
        stopAudioAndVibration()

        val startedAtMs = System.currentTimeMillis()
        currentIncidentId = incidentId
        currentStartedAtMs = startedAtMs

        val fullState = payload + mapOf(
            "silenced" to "false",
            "timed_out" to "false",
            "ring_phase" to "initial_ring",
            "started_at_ms" to startedAtMs.toString(),
        )
        Log.i(TAG, "Starting locked-screen alarm for $incidentId")
        saveActiveAlarmState(applicationContext, fullState)

        acquireWakeLocks()
        val notification = buildAlarmNotification(
            payload = payload,
            silenced = false,
            timedOut = false,
        )
        startAsForeground(notification)
        startAudioAndVibration()
        scheduleInitialCadence(startedAtMs)

        onAlarmStateChangedListener?.invoke(fullState)
    }

    private fun handleSilenceAlarm() {
        val existing = getActiveAlarmState(applicationContext)
        cancelCadenceTimers()
        stopAudioAndVibration()
        releaseScreenWakeLock()

        if (existing != null) {
            val updated = existing.toMutableMap().apply {
                this["silenced"] = "true"
                this["ring_phase"] = "silenced"
            }
            saveActiveAlarmState(applicationContext, updated)
            val notification = buildAlarmNotification(
                payload = updated,
                silenced = true,
                timedOut = updated["timed_out"] == "true",
            )
            startAsForeground(notification)
            onAlarmStateChangedListener?.invoke(updated)
        }
    }

    private fun handleStopAlarm(targetIncidentId: String?, reason: String) {
        val activeId = currentIncidentId ?: getActiveAlarmState(applicationContext)?.get("incident_id")
        if (targetIncidentId != null && activeId != null && targetIncidentId != activeId) {
            return
        }

        cancelCadenceTimers()
        stopAudioAndVibration()
        releaseAllWakeLocks()

        val stoppedId = activeId ?: targetIncidentId
        currentIncidentId = null
        currentStartedAtMs = 0L
        clearActiveAlarmState(applicationContext)

        val manager = applicationContext.getSystemService(NotificationManager::class.java)
        manager.cancel(ALARM_NOTIFICATION_ID)
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()

        if (stoppedId != null) {
            onAlarmStoppedListener?.invoke(stoppedId, reason)
        }
    }

    private fun scheduleInitialCadence(startedAtMs: Long) {
        val handler = Handler(Looper.getMainLooper())
        cadenceHandler = handler

        // After 5m initial continuous ring -> pause, then re-ring 30s every 2m up to 30m total
        handler.postDelayed(
            {
                val state = getActiveAlarmState(applicationContext)
                if (state == null || state["silenced"] == "true") return@postDelayed

                val elapsed = System.currentTimeMillis() - startedAtMs
                if (elapsed >= MAX_TOTAL_ALERT_MS) {
                    enterTimedOutState(state)
                    return@postDelayed
                }

                stopAudioAndVibration()
                releaseScreenWakeLock()
                val pauseState = state.toMutableMap().apply {
                    this["ring_phase"] = "rering_pause"
                }
                saveActiveAlarmState(applicationContext, pauseState)
                startAsForeground(
                    buildAlarmNotification(
                        payload = pauseState,
                        silenced = false,
                        timedOut = false,
                        statusOverride = "Unacknowledged SOS — next 30s re-ring in 2m",
                    )
                )
                onAlarmStateChangedListener?.invoke(pauseState)
                scheduleNextReRing(handler, startedAtMs, RERING_PAUSE_MS)
            },
            INITIAL_CONTINUOUS_RING_MS
        )
    }

    private fun scheduleNextReRing(handler: Handler, startedAtMs: Long, delayMs: Long) {
        handler.postDelayed(
            {
                val state = getActiveAlarmState(applicationContext)
                if (state == null || state["silenced"] == "true") return@postDelayed

                val elapsed = System.currentTimeMillis() - startedAtMs
                if (elapsed >= MAX_TOTAL_ALERT_MS) {
                    enterTimedOutState(state)
                    return@postDelayed
                }

                val remainingTotal = MAX_TOTAL_ALERT_MS - elapsed
                val burstDuration = minOf(RERING_BURST_MS, remainingTotal)
                val burstState = state.toMutableMap().apply {
                    this["ring_phase"] = "rering_burst"
                }
                saveActiveAlarmState(applicationContext, burstState)
                acquireScreenWakeLock()
                startAudioAndVibration()
                startAsForeground(
                    buildAlarmNotification(
                        payload = burstState,
                        silenced = false,
                        timedOut = false,
                    )
                )
                onAlarmStateChangedListener?.invoke(burstState)

                handler.postDelayed(
                    {
                        val cur = getActiveAlarmState(applicationContext)
                        if (cur == null || cur["silenced"] == "true") return@postDelayed

                        stopAudioAndVibration()
                        releaseScreenWakeLock()

                        val nowElapsed = System.currentTimeMillis() - startedAtMs
                        if (nowElapsed >= MAX_TOTAL_ALERT_MS) {
                            enterTimedOutState(cur)
                            return@postDelayed
                        }

                        val pausedAgain = cur.toMutableMap().apply {
                            this["ring_phase"] = "rering_pause"
                        }
                        saveActiveAlarmState(applicationContext, pausedAgain)
                        startAsForeground(
                            buildAlarmNotification(
                                payload = pausedAgain,
                                silenced = false,
                                timedOut = false,
                                statusOverride = "Unacknowledged SOS — re-ringing every 2m",
                            )
                        )
                        onAlarmStateChangedListener?.invoke(pausedAgain)
                        scheduleNextReRing(
                            handler,
                            startedAtMs,
                            RERING_INTERVAL_MS - burstDuration,
                        )
                    },
                    burstDuration
                )
            },
            delayMs
        )
    }

    private fun enterTimedOutState(state: Map<String, String>) {
        cancelCadenceTimers()
        stopAudioAndVibration()
        releaseAllWakeLocks()

        val timedOutState = state.toMutableMap().apply {
            this["timed_out"] = "true"
            this["ring_phase"] = "timed_out"
        }
        saveActiveAlarmState(applicationContext, timedOutState)
        startAsForeground(
            buildAlarmNotification(
                payload = timedOutState,
                silenced = false,
                timedOut = true,
            )
        )
        onAlarmStateChangedListener?.invoke(timedOutState)
    }

    private fun startAsForeground(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                ALARM_NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
            )
        } else {
            startForeground(ALARM_NOTIFICATION_ID, notification)
        }
    }

    private fun buildAlarmNotification(
        payload: Map<String, String>,
        silenced: Boolean,
        timedOut: Boolean,
        statusOverride: String? = null,
    ): Notification {
        val incidentId = payload["incident_id"] ?: ""
        val studentId = payload["student_id"] ?: "Student"
        val haven = payload["nearest_haven_name"] ?: "Campus Dispatch"
        val locSummary = payload["location_summary"] ?: "location status pending"
        val otpCode = payload["visual_otp_code"] ?: ""

        val targetActivity = if (silenced) MainActivity::class.java else GuardAlarmActivity::class.java
        val launchIntent = Intent(applicationContext, targetActivity).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_ASAP_ALARM, !silenced)
            putExtra(EXTRA_INCIDENT_ID, incidentId)
        }
        val fullScreenPendingIntent = PendingIntent.getActivity(
            applicationContext,
            ALARM_NOTIFICATION_ID,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val title = when {
            silenced -> "SILENCED — Unacknowledged SOS: $studentId"
            timedOut -> "UNACKNOWLEDGED SOS (30m limit): $studentId"
            else -> "ASAP SOS ALERT — $studentId ($otpCode)"
        }
        val body = statusOverride ?: "$haven • $locSummary"

        return NotificationCompat.Builder(applicationContext, ALARM_CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setOngoing(true)
            .setAutoCancel(false)
            .setContentIntent(fullScreenPendingIntent)
            .apply {
                if (!silenced && !timedOut) {
                    setFullScreenIntent(fullScreenPendingIntent, true)
                }
            }
            .build()
    }

    private fun acquireWakeLocks() {
        try {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            if (partialWakeLock == null) {
                partialWakeLock = pm.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "ASAPGuard::AlarmPartialLock",
                ).apply { setReferenceCounted(false) }
            }
            partialWakeLock?.acquire(MAX_TOTAL_ALERT_MS + 60_000L)
        } catch (e: Exception) {
            Log.w(TAG, "Partial wakelock failed: ${e.javaClass.simpleName}")
        }
        acquireScreenWakeLock()
    }

    @Suppress("DEPRECATION")
    private fun acquireScreenWakeLock() {
        try {
            releaseScreenWakeLock()
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            screenWakeLock = pm.newWakeLock(
                PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
                "ASAPGuard::AlarmScreenWakeLock",
            ).apply {
                setReferenceCounted(false)
                acquire(SCREEN_WAKE_MS)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Screen wakelock failed: ${e.javaClass.simpleName}")
        }
    }

    private fun releaseScreenWakeLock() {
        try {
            if (screenWakeLock?.isHeld == true) screenWakeLock?.release()
        } catch (_: Exception) {
        } finally {
            screenWakeLock = null
        }
    }

    private fun releaseAllWakeLocks() {
        releaseScreenWakeLock()
        try {
            if (partialWakeLock?.isHeld == true) partialWakeLock?.release()
        } catch (_: Exception) {
        } finally {
            partialWakeLock = null
        }
    }

    private fun resolveAlarmUri(): Uri? {
        return RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
    }

    private fun startAudioAndVibration() {
        stopAudioAndVibration()
        startVibration()

        val uri = resolveAlarmUri()
        if (uri != null) {
            try {
                val player = MediaPlayer().apply {
                    setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_ALARM)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                            .setLegacyStreamType(AudioManager.STREAM_ALARM)
                            .build()
                    )
                    setDataSource(applicationContext, uri)
                    isLooping = true
                    prepare()
                    start()
                }
                mediaPlayer = player
                return
            } catch (_: Exception) {
                // Fall back to ToneGenerator below on emulators missing default alarm ringtone.
            }
        }

        try {
            val tg = ToneGenerator(AudioManager.STREAM_ALARM, 100)
            val handler = Handler(Looper.getMainLooper())
            val beeper = object : Runnable {
                override fun run() {
                    if (toneGenerator != null) {
                        toneGenerator?.startTone(ToneGenerator.TONE_CDMA_EMERGENCY_RINGBACK, 450)
                        handler.postDelayed(this, 850)
                    }
                }
            }
            toneGenerator = tg
            toneHandler = handler
            toneRunnable = beeper
            handler.post(beeper)
        } catch (_: Exception) {
        }
    }

    @Suppress("DEPRECATION")
    private fun startVibration() {
        try {
            val vib = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val vm = getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager
                vm.defaultVibrator
            } else {
                getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
            }
            vibrator = vib
            if (!vib.hasVibrator()) return
            val pattern = longArrayOf(0, 600, 300)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val attrs = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
                vib.vibrate(VibrationEffect.createWaveform(pattern, 0), attrs)
            } else {
                vib.vibrate(pattern, 0)
            }
        } catch (_: Exception) {
        }
    }

    private fun stopAudioAndVibration() {
        try {
            mediaPlayer?.stop()
            mediaPlayer?.release()
        } catch (_: Exception) {
        }
        mediaPlayer = null

        toneRunnable?.let { toneHandler?.removeCallbacks(it) }
        toneRunnable = null
        toneHandler = null
        try {
            toneGenerator?.release()
        } catch (_: Exception) {
        }
        toneGenerator = null

        try {
            vibrator?.cancel()
        } catch (_: Exception) {
        }
        vibrator = null
    }

    private fun cancelCadenceTimers() {
        cadenceHandler?.removeCallbacksAndMessages(null)
        cadenceHandler = null
    }

    override fun onDestroy() {
        cancelCadenceTimers()
        stopAudioAndVibration()
        releaseAllWakeLocks()
        super.onDestroy()
    }

    companion object {
        private const val TAG = "GuardAlarmFGS"
        private const val PREFS_NAME = "asap_guard_alarm_prefs"
        private const val KEY_GUARD_LOGGED_IN = "guard_logged_in"
        private const val KEY_ACTIVE_ALARM_JSON = "active_alarm_json"
        private const val KEY_CANCELLED_NOTICE_JSON = "pending_cancelled_notice_json"

        const val ALARM_CHANNEL_ID = "asap_guard_emergency_alarm_v1"
        const val CANCELLED_CHANNEL_ID = "asap_guard_sos_alerts"
        const val ALARM_NOTIFICATION_ID = 4201
        const val CANCELLED_NOTIFICATION_ID = 4202
        const val URGENT_REVIEW_NOTIFICATION_ID = 4203

        const val INITIAL_CONTINUOUS_RING_MS = 5 * 60 * 1000L
        const val RERING_BURST_MS = 30 * 1000L
        const val RERING_PAUSE_MS = 2 * 60 * 1000L
        const val RERING_INTERVAL_MS = 2 * 60 * 1000L
        const val MAX_TOTAL_ALERT_MS = 30 * 60 * 1000L
        const val SCREEN_WAKE_MS = 15_000L

        const val ACTION_START_ALARM = "com.asap.guard.ACTION_START_ALARM"
        const val ACTION_SILENCE_ALARM = "com.asap.guard.ACTION_SILENCE_ALARM"
        const val ACTION_STOP_ALARM = "com.asap.guard.ACTION_STOP_ALARM"

        const val EXTRA_ASAP_ALARM = "asap_alarm"
        const val EXTRA_INCIDENT_ID = "incident_id"
        const val EXTRA_STOP_REASON = "stop_reason"

        var onAlarmStateChangedListener: ((Map<String, String>) -> Unit)? = null
        var onAlarmStoppedListener: ((String, String) -> Unit)? = null
        var onCancelledNoticeListener: ((Map<String, String>) -> Unit)? = null

        fun setGuardLoggedIn(context: Context, loggedIn: Boolean) {
            context.applicationContext
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_GUARD_LOGGED_IN, loggedIn)
                .apply()
        }

        fun isGuardLoggedIn(context: Context): Boolean {
            return context.applicationContext
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .getBoolean(KEY_GUARD_LOGGED_IN, false)
        }

        fun hasUnstoppedAlarm(context: Context): Boolean {
            return getActiveAlarmState(context) != null
        }

        fun getActiveAlarmState(context: Context): Map<String, String>? {
            val raw = context.applicationContext
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .getString(KEY_ACTIVE_ALARM_JSON, null)
                ?: return null
            return try {
                val obj = JSONObject(raw)
                val map = mutableMapOf<String, String>()
                val keys = obj.keys()
                while (keys.hasNext()) {
                    val k = keys.next()
                    map[k] = obj.optString(k, "")
                }
                if (map["incident_id"].isNullOrBlank()) null else map
            } catch (_: Exception) {
                null
            }
        }

        private fun saveActiveAlarmState(context: Context, state: Map<String, String>) {
            val obj = JSONObject()
            for ((k, v) in state) {
                obj.put(k, v)
            }
            context.applicationContext
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY_ACTIVE_ALARM_JSON, obj.toString())
                .commit()
        }

        private fun clearActiveAlarmState(context: Context) {
            context.applicationContext
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .remove(KEY_ACTIVE_ALARM_JSON)
                .commit()
        }

        fun recordCancelledNotice(context: Context, incidentId: String, studentId: String) {
            val notice = mapOf("incident_id" to incidentId, "student_id" to studentId)
            val obj = JSONObject(notice)
            context.applicationContext
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY_CANCELLED_NOTICE_JSON, obj.toString())
                .apply()
            onCancelledNoticeListener?.invoke(notice)
        }

        fun popCancelledNotice(context: Context): Map<String, String>? {
            val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val raw = prefs.getString(KEY_CANCELLED_NOTICE_JSON, null) ?: return null
            prefs.edit().remove(KEY_CANCELLED_NOTICE_JSON).apply()
            return try {
                val obj = JSONObject(raw)
                mapOf(
                    "incident_id" to obj.optString("incident_id", ""),
                    "student_id" to obj.optString("student_id", ""),
                )
            } catch (_: Exception) {
                null
            }
        }

        fun showCancelledNotification(context: Context, incidentId: String, studentId: String) {
            val appCtx = context.applicationContext
            ensureCancelledChannel(appCtx)
            val launchIntent = Intent(appCtx, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            }
            val pi = PendingIntent.getActivity(
                appCtx,
                CANCELLED_NOTIFICATION_ID,
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val notif = NotificationCompat.Builder(appCtx, CANCELLED_CHANNEL_ID)
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle("SOS Cancelled by Student")
                .setContentText("Cancelled by student ($studentId) with PIN")
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setAutoCancel(true)
                .setContentIntent(pi)
                .build()
            appCtx.getSystemService(NotificationManager::class.java)
                .notify(CANCELLED_NOTIFICATION_ID, notif)
        }

        fun showUrgentReviewNotification(
            context: Context,
            incidentId: String,
            title: String,
            body: String,
        ) {
            val appCtx = context.applicationContext
            ensureCancelledChannel(appCtx)
            val launchIntent = Intent(appCtx, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
                putExtra(EXTRA_INCIDENT_ID, incidentId)
            }
            val pi = PendingIntent.getActivity(
                appCtx,
                URGENT_REVIEW_NOTIFICATION_ID + incidentId.hashCode(),
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val notif = NotificationCompat.Builder(appCtx, CANCELLED_CHANNEL_ID)
                .setSmallIcon(android.R.drawable.ic_dialog_alert)
                .setContentTitle(title)
                .setContentText(body)
                .setPriority(NotificationCompat.PRIORITY_MAX)
                .setCategory(NotificationCompat.CATEGORY_ALARM)
                .setDefaults(NotificationCompat.DEFAULT_ALL)
                .setAutoCancel(true)
                .setContentIntent(pi)
                .build()
            appCtx.getSystemService(NotificationManager::class.java)
                .notify(URGENT_REVIEW_NOTIFICATION_ID + (incidentId.hashCode() and 0x0FFF), notif)
        }

        fun startAlarm(context: Context, payload: Map<String, String>) {
            val intent = Intent(context.applicationContext, GuardAlarmForegroundService::class.java).apply {
                action = ACTION_START_ALARM
                for ((k, v) in payload) {
                    putExtra(k, v)
                }
            }
            ContextCompat.startForegroundService(context.applicationContext, intent)
        }

        fun silenceAlarm(context: Context) {
            if (getActiveAlarmState(context) == null) return
            val intent = Intent(context.applicationContext, GuardAlarmForegroundService::class.java).apply {
                action = ACTION_SILENCE_ALARM
            }
            ContextCompat.startForegroundService(context.applicationContext, intent)
        }

        fun stopAlarm(context: Context, incidentId: String? = null, reason: String = "stopped") {
            val existing = getActiveAlarmState(context)
            if (existing == null) {
                onAlarmStoppedListener?.invoke(incidentId ?: "", reason)
                return
            }
            if (incidentId != null && existing["incident_id"] != incidentId) {
                return
            }
            val intent = Intent(context.applicationContext, GuardAlarmForegroundService::class.java).apply {
                action = ACTION_STOP_ALARM
                if (incidentId != null) putExtra(EXTRA_INCIDENT_ID, incidentId)
                putExtra(EXTRA_STOP_REASON, reason)
            }
            context.applicationContext.startService(intent)
        }

        private fun ensureAlarmChannel(context: Context) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val manager = context.getSystemService(NotificationManager::class.java)
                if (manager.getNotificationChannel(ALARM_CHANNEL_ID) == null) {
                    val channel = NotificationChannel(
                        ALARM_CHANNEL_ID,
                        "ASAP Guard Emergency Alarm",
                        NotificationManager.IMPORTANCE_HIGH,
                    ).apply {
                        description = "Full-screen campus SOS alarms on Alarm audio stream."
                        lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                        setBypassDnd(true)
                        // Audio played continuously on USAGE_ALARM inside GuardAlarmForegroundService
                        setSound(null, null)
                        enableVibration(false)
                    }
                    manager.createNotificationChannel(channel)
                }
            }
        }

        private fun ensureCancelledChannel(context: Context) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val manager = context.getSystemService(NotificationManager::class.java)
                if (manager.getNotificationChannel(CANCELLED_CHANNEL_ID) == null) {
                    val channel = NotificationChannel(
                        CANCELLED_CHANNEL_ID,
                        "ASAP SOS Emergency Alerts",
                        NotificationManager.IMPORTANCE_HIGH,
                    ).apply {
                        description = "Urgent campus SOS alerts and status notices"
                    }
                    manager.createNotificationChannel(channel)
                }
            }
        }

        private fun extractPayload(intent: Intent): Map<String, String> {
            return mapOf(
                "incident_id" to (intent.getStringExtra("incident_id") ?: ""),
                "student_id" to (intent.getStringExtra("student_id") ?: "Student"),
                "nearest_haven_name" to (intent.getStringExtra("nearest_haven_name") ?: "Campus Security Dispatch"),
                "location_status" to (intent.getStringExtra("location_status") ?: "unavailable"),
                "location_age_seconds" to (intent.getStringExtra("location_age_seconds") ?: ""),
                "location_summary" to (intent.getStringExtra("location_summary") ?: "location status pending"),
                "visual_otp_code" to (intent.getStringExtra("visual_otp_code") ?: ""),
                "visual_otp_color" to (intent.getStringExtra("visual_otp_color") ?: "#FFBF00"),
                "is_duress" to (intent.getStringExtra("is_duress") ?: "false"),
            )
        }
    }
}
