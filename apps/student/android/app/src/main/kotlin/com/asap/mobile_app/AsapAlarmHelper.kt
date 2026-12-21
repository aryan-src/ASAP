package com.asap.mobile_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.media.ToneGenerator
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat

object AsapAlarmHelper {
    private const val TAG = "AsapAlarmHelper"
    private const val ALARM_CHANNEL_ID = "asap_emergency_alarm"
    private const val ALARM_NOTIFICATION_ID = 4201
    private const val SCREEN_WAKE_TIMEOUT_MS = 10_000L

    private var mediaPlayer: MediaPlayer? = null
    private var toneGenerator: ToneGenerator? = null
    private var toneHandler: Handler? = null
    private var toneRunnable: Runnable? = null

    private var scheduledHandler: Handler? = null
    private var scheduledRunnable: Runnable? = null
    private var testWakeLock: PowerManager.WakeLock? = null
    private var screenWakeLock: PowerManager.WakeLock? = null
    private var lastTriggeredIncidentId: String? = null
    private var lastTriggeredAtMs: Long = 0L

    var onActiveAlertListener: ((Map<String, String>) -> Unit)? = null

    fun canUseFullScreenIntent(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val manager = context.getSystemService(NotificationManager::class.java)
            return manager.canUseFullScreenIntent()
        }
        return true
    }

    fun scheduleDelayedEmergencyAlert(
        context: Context,
        delayMs: Long,
        payload: Map<String, String>
    ) {
        cancelScheduledAlert()
        val appContext = context.applicationContext

        val powerManager = appContext.getSystemService(Context.POWER_SERVICE) as PowerManager
        testWakeLock = powerManager.newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK,
            "ASAP::LockScreenTestWakeLock"
        ).apply {
            acquire(delayMs + 10_000L)
        }

        val handler = Handler(Looper.getMainLooper())
        val runnable = Runnable {
            try {
                triggerEmergencyAlert(appContext, payload)
            } finally {
                if (testWakeLock?.isHeld == true) {
                    testWakeLock?.release()
                }
                testWakeLock = null
            }
        }
        scheduledHandler = handler
        scheduledRunnable = runnable
        handler.postDelayed(runnable, delayMs)
    }

    fun cancelScheduledAlert() {
        scheduledRunnable?.let { scheduledHandler?.removeCallbacks(it) }
        scheduledRunnable = null
        if (testWakeLock?.isHeld == true) {
            testWakeLock?.release()
        }
        testWakeLock = null
    }

    fun triggerEmergencyAlert(context: Context, payload: Map<String, String>) {
        val incidentId = payload["incident_id"] ?: "INC_TEST"
        val now = System.currentTimeMillis()
        if (incidentId == lastTriggeredIncidentId && (now - lastTriggeredAtMs) < 5_000L) {
            return
        }
        lastTriggeredIncidentId = incidentId
        lastTriggeredAtMs = now

        val appContext = context.applicationContext
        // Physically light up sleeping/locked Android displays before firing full-screen intent
        acquireScreenWakeLock(appContext, incidentId)
        ensureAlarmChannel(appContext)
        startAlarmSound(appContext)

        val fullScreenIntent = Intent(appContext, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra("asap_alert", true)
            putExtra("incident_id", payload["incident_id"] ?: "INC_TEST")
            putExtra("student_id", payload["student_id"] ?: "STU_101")
            putExtra("haven_name", payload["haven_name"] ?: "24/7 Library Desk")
            putExtra("distance_m", payload["distance_m"] ?: "116.4")
            putExtra("visual_otp_color", payload["visual_otp_color"] ?: "#FFBF00")
            putExtra("visual_otp_code", payload["visual_otp_code"] ?: "AMBER FALCON")
        }

        val fullScreenPendingIntent = PendingIntent.getActivity(
            appContext,
            ALARM_NOTIFICATION_ID,
            fullScreenIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val studentId = payload["student_id"] ?: "STU_101"
        val havenName = payload["haven_name"] ?: "24/7 Library Desk"
        val otpCode = payload["visual_otp_code"] ?: "AMBER FALCON"

        val notification = NotificationCompat.Builder(appContext, ALARM_CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentTitle("🚨 ASAP SOS ALERT — $otpCode")
            .setContentText("Student $studentId alerted near $havenName")
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setOngoing(true)
            .setAutoCancel(false)
            .setContentIntent(fullScreenPendingIntent)
            .setFullScreenIntent(fullScreenPendingIntent, true)
            .build()

        val manager = appContext.getSystemService(NotificationManager::class.java)
        manager.notify(ALARM_NOTIFICATION_ID, notification)

        // Also notify active Flutter UI immediately if MainActivity is already alive
        onActiveAlertListener?.invoke(payload)
    }

    fun stopAlarm(context: Context) {
        cancelScheduledAlert()
        stopAlarmSound()
        releaseScreenWakeLock()
        lastTriggeredIncidentId = null
        lastTriggeredAtMs = 0L
        val manager = context.applicationContext.getSystemService(NotificationManager::class.java)
        manager.cancel(ALARM_NOTIFICATION_ID)
    }

    @Suppress("DEPRECATION")
    private fun acquireScreenWakeLock(context: Context, incidentId: String) {
        try {
            releaseScreenWakeLock()
            val powerManager = context.getSystemService(Context.POWER_SERVICE) as PowerManager
            screenWakeLock = powerManager.newWakeLock(
                PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
                "ASAP::EmergencyScreenWakeLock"
            ).apply {
                setReferenceCounted(false)
                acquire(SCREEN_WAKE_TIMEOUT_MS)
            }
            Log.i(TAG, "Acquired 10s screen wake lock for $incidentId")
        } catch (e: Exception) {
            Log.w(TAG, "Could not acquire screen wake lock for $incidentId: ${e.message}")
        }
    }

    private fun releaseScreenWakeLock() {
        try {
            if (screenWakeLock?.isHeld == true) {
                screenWakeLock?.release()
            }
        } catch (_: Exception) {
            // Ignore release errors if wake lock timed out automatically
        } finally {
            screenWakeLock = null
        }
    }

    private fun resolveAlarmUri(): Uri? {
        return RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
    }

    private fun ensureAlarmChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = context.getSystemService(NotificationManager::class.java)
            if (manager.getNotificationChannel(ALARM_CHANNEL_ID) == null) {
                val alarmAttributes = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()

                val channel = NotificationChannel(
                    ALARM_CHANNEL_ID,
                    "ASAP Emergency Alarm",
                    NotificationManager.IMPORTANCE_HIGH
                ).apply {
                    description = "Full-screen campus emergency alerts overriding silent mode."
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                    setBypassDnd(true)
                    enableVibration(true)
                    setSound(resolveAlarmUri(), alarmAttributes)
                }
                manager.createNotificationChannel(channel)
            }
        }
    }

    private fun startAlarmSound(context: Context) {
        stopAlarmSound()

        val alarmUri = resolveAlarmUri()
        if (alarmUri != null) {
            try {
                val player = MediaPlayer().apply {
                    setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_ALARM)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                            .setLegacyStreamType(AudioManager.STREAM_ALARM)
                            .build()
                    )
                    setDataSource(context, alarmUri)
                    isLooping = true
                    prepare()
                    start()
                }
                mediaPlayer = player
                return
            } catch (_: Exception) {
                // Fallback to ToneGenerator below if ringtone playback fails on emulator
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
            // Ignore audio hardware init errors on headless environments
        }
    }

    private fun stopAlarmSound() {
        try {
            mediaPlayer?.stop()
            mediaPlayer?.release()
        } catch (_: Exception) {
            // Ignore release errors
        }
        mediaPlayer = null

        toneRunnable?.let { toneHandler?.removeCallbacks(it) }
        toneRunnable = null
        toneHandler = null
        try {
            toneGenerator?.release()
        } catch (_: Exception) {
            // Ignore release errors
        }
        toneGenerator = null
    }
}
