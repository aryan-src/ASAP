package com.asap.guard

import android.Manifest
import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

open class MainActivity : FlutterActivity() {

    protected open val isAlarmOverlayActivity: Boolean = false
    private var methodChannel: MethodChannel? = null
    private var pendingNotificationResult: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        syncLockScreenFlagsWithActiveAlarm()
        super.onCreate(savedInstanceState)
        syncLockScreenFlagsWithActiveAlarm()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        syncLockScreenFlagsWithActiveAlarm()
        val state = GuardAlarmForegroundService.getActiveAlarmState(this)
        if (state != null) {
            methodChannel?.invokeMethod("onAlarmStateChanged", state)
        }
    }

    override fun onStart() {
        super.onStart()
        syncLockScreenFlagsWithActiveAlarm()
    }

    override fun onResume() {
        super.onResume()
        attachAlarmServiceListeners()
        if (isAlarmOverlayActivity && !hasVisibleAlarmOverlay() && isDeviceLocked()) {
            updateLockScreenFlags(active = false, keepShowWhenLocked = false)
            finish()
            return
        }
        syncLockScreenFlagsWithActiveAlarm()
    }

    override fun onPause() {
        super.onPause()
        if (!isAlarmOverlayActivity || !hasVisibleAlarmOverlay()) {
            updateLockScreenFlags(active = false, keepShowWhenLocked = false)
        }
    }

    private fun finishAlarmOverlayIfLocked() {
        if (isAlarmOverlayActivity && !isFinishing && !isDestroyed && isDeviceLocked()) {
            updateLockScreenFlags(active = false, keepShowWhenLocked = false)
            finish()
        }
    }

    private fun attachAlarmServiceListeners() {
        if (methodChannel == null) return
        activeListenerHost = this
        GuardAlarmForegroundService.onAlarmStateChangedListener = { state ->
            runOnUiThread {
                syncLockScreenFlagsWithActiveAlarm()
                methodChannel?.invokeMethod("onAlarmStateChanged", state)
            }
        }
        GuardAlarmForegroundService.onAlarmStoppedListener = { incidentId, reason ->
            runOnUiThread {
                updateLockScreenFlags(active = false)
                methodChannel?.invokeMethod(
                    "onAlarmStopped",
                    mapOf("incident_id" to incidentId, "reason" to reason),
                )
                finishAlarmOverlayIfLocked()
            }
        }
        GuardAlarmForegroundService.onCancelledNoticeListener = { notice ->
            runOnUiThread {
                methodChannel?.invokeMethod("onCancelledNotice", notice)
                finishAlarmOverlayIfLocked()
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME)
        methodChannel = channel
        attachAlarmServiceListeners()

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "setGuardLoggedIn" -> {
                    val loggedIn = call.argument<Boolean>("loggedIn") ?: false
                    GuardAlarmForegroundService.setGuardLoggedIn(this, loggedIn)
                    result.success(true)
                }

                "getActiveAlarmState" -> {
                    result.success(GuardAlarmForegroundService.getActiveAlarmState(this))
                }

                "popPendingCancelledNotice" -> {
                    result.success(GuardAlarmForegroundService.popCancelledNotice(this))
                }

                "triggerAlarmNow" -> {
                    val payload = extractPayloadMap(call.arguments)
                    GuardAlarmForegroundService.startAlarm(this, payload)
                    syncLockScreenFlagsWithActiveAlarm()
                    result.success(true)
                }

                "silenceAlarm" -> {
                    GuardAlarmForegroundService.silenceAlarm(this)
                    updateLockScreenFlags(active = false)
                    result.success(true)
                    finishAlarmOverlayIfLocked()
                }

                "stopAlarm" -> {
                    val incidentId = call.argument<String>("incidentId")
                    val reason = call.argument<String>("reason") ?: "stopped"
                    GuardAlarmForegroundService.stopAlarm(this, incidentId = incidentId, reason = reason)
                    updateLockScreenFlags(active = false)
                    result.success(true)
                    finishAlarmOverlayIfLocked()
                }

                "getSetupCheckStatus" -> {
                    result.success(readSetupCheckStatus())
                }

                "requestNotificationPermission" -> {
                    handleNotificationPermissionRequest(result)
                }

                "openFullScreenIntentSettings" -> {
                    openFullScreenIntentSettings()
                    result.success(true)
                }

                "openBatteryOptimizationSettings" -> {
                    openSettingsScreen(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                    result.success(true)
                }

                "openAlarmVolumeSettings" -> {
                    openSettingsScreen(Settings.ACTION_SOUND_SETTINGS)
                    result.success(true)
                }

                "openDndPolicySettings" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        openSettingsScreen(Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS)
                    } else {
                        openSettingsScreen(Settings.ACTION_SOUND_SETTINGS)
                    }
                    result.success(true)
                }

                else -> result.notImplemented()
            }
        }
    }

    private fun readSetupCheckStatus(): Map<String, Any> {
        val notificationsGranted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }

        val notificationManager = getSystemService(NotificationManager::class.java)
        val fullScreenIntentGranted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            notificationManager.canUseFullScreenIntent()
        } else {
            true
        }

        val batteryOptimizationIgnored = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            pm.isIgnoringBatteryOptimizations(packageName)
        } else {
            true
        }

        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val curVol = audioManager.getStreamVolume(AudioManager.STREAM_ALARM)
        val maxVol = audioManager.getStreamMaxVolume(AudioManager.STREAM_ALARM).coerceAtLeast(1)
        val alarmVolumePercent = ((curVol * 100.0) / maxVol).toInt().coerceIn(0, 100)

        val dndPolicyAccessGranted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            notificationManager.isNotificationPolicyAccessGranted
        } else {
            true
        }

        val interruptionFilter = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            when (notificationManager.currentInterruptionFilter) {
                NotificationManager.INTERRUPTION_FILTER_ALL -> "all"
                NotificationManager.INTERRUPTION_FILTER_PRIORITY -> "priority"
                NotificationManager.INTERRUPTION_FILTER_ALARMS -> "alarms"
                NotificationManager.INTERRUPTION_FILTER_NONE -> "none"
                else -> "unknown"
            }
        } else {
            "all"
        }

        return mapOf(
            "notificationsGranted" to notificationsGranted,
            "fullScreenIntentGranted" to fullScreenIntentGranted,
            "batteryOptimizationIgnored" to batteryOptimizationIgnored,
            "alarmVolumePercent" to alarmVolumePercent,
            "dndPolicyAccessGranted" to dndPolicyAccessGranted,
            "interruptionFilter" to interruptionFilter,
        )
    }

    private fun handleNotificationPermissionRequest(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(true)
            return
        }
        val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        if (granted) {
            result.success(true)
            return
        }
        pendingNotificationResult = result
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQ_POST_NOTIFICATIONS,
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_POST_NOTIFICATIONS) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            pendingNotificationResult?.success(granted)
            pendingNotificationResult = null
            if (!granted) {
                openAppNotificationSettings()
            }
        }
    }

    private fun openAppNotificationSettings() {
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            }
        } else {
            Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.parse("package:$packageName"),
            )
        }
        safeStartActivity(intent)
    }

    private fun openFullScreenIntentSettings() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val intent = Intent(
                Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT,
                Uri.parse("package:$packageName"),
            )
            safeStartActivity(intent)
        } else {
            openAppNotificationSettings()
        }
    }

    private fun openSettingsScreen(action: String) {
        safeStartActivity(Intent(action))
    }

    private fun safeStartActivity(intent: Intent) {
        try {
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(intent)
        } catch (_: Exception) {
            try {
                startActivity(
                    Intent(
                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.parse("package:$packageName"),
                    )
                )
            } catch (_: Exception) {
            }
        }
    }

    protected fun hasVisibleAlarmOverlay(): Boolean {
        val loggedIn = GuardAlarmForegroundService.isGuardLoggedIn(this)
        val activeState = if (loggedIn) GuardAlarmForegroundService.getActiveAlarmState(this) else null
        return activeState != null && activeState["silenced"] != "true"
    }

    protected fun isDeviceLocked(): Boolean {
        val km = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        return km.isKeyguardLocked
    }

    protected fun syncLockScreenFlagsWithActiveAlarm() {
        if (!isAlarmOverlayActivity) {
            // Normal MainActivity (dashboard / incident list / details) must never
            // wake the screen or appear over keyguard when no overlay alarm runs.
            updateLockScreenFlags(active = false, keepShowWhenLocked = false)
            return
        }
        val loggedIn = GuardAlarmForegroundService.isGuardLoggedIn(this)
        val activeState = if (loggedIn) GuardAlarmForegroundService.getActiveAlarmState(this) else null
        val isAlerting = activeState != null && activeState["silenced"] != "true"
        val isRinging = isAlerting && activeState["timed_out"] != "true"
        updateLockScreenFlags(active = isRinging, keepShowWhenLocked = isAlerting)
    }

    protected fun updateLockScreenFlags(active: Boolean, keepShowWhenLocked: Boolean = active) {
        val showLocked = active || keepShowWhenLocked
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(showLocked)
            setTurnScreenOn(active)
        } else {
            @Suppress("DEPRECATION")
            if (showLocked) {
                window.addFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED)
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED)
            }
            @Suppress("DEPRECATION")
            if (active) {
                window.addFlags(WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON)
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON)
            }
        }

        if (active) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    @Suppress("UNUSED_PARAMETER")
    private fun requestUnlockIfLocked() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val km = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
            if (km.isKeyguardLocked) {
                km.requestDismissKeyguard(this, null)
            }
        }
    }

    private fun extractPayloadMap(arguments: Any?): Map<String, String> {
        val raw = arguments as? Map<*, *> ?: emptyMap<Any?, Any?>()
        return mapOf(
            "incident_id" to (raw["incident_id"]?.toString() ?: ""),
            "student_id" to (raw["student_id"]?.toString() ?: "Student"),
            "nearest_haven_name" to (raw["nearest_haven_name"]?.toString() ?: "Campus Security Dispatch"),
            "location_status" to (raw["location_status"]?.toString() ?: "unavailable"),
            "location_age_seconds" to (raw["location_age_seconds"]?.toString() ?: ""),
            "location_summary" to (raw["location_summary"]?.toString() ?: "GPS unavailable"),
            "visual_otp_code" to (raw["visual_otp_code"]?.toString() ?: ""),
            "visual_otp_color" to (raw["visual_otp_color"]?.toString() ?: "#FFBF00"),
            "is_duress" to (raw["is_duress"]?.toString() ?: "false"),
        )
    }

    override fun onDestroy() {
        if (activeListenerHost === this) {
            activeListenerHost = null
            GuardAlarmForegroundService.onAlarmStateChangedListener = null
            GuardAlarmForegroundService.onAlarmStoppedListener = null
            GuardAlarmForegroundService.onCancelledNoticeListener = null
        }
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL_NAME = "com.asap.guard/alarm"
        private const val REQ_POST_NOTIFICATIONS = 4302
        private var activeListenerHost: MainActivity? = null
    }
}
