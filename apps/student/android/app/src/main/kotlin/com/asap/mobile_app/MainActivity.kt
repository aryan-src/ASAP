package com.asap.mobile_app

import android.Manifest
import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    private var methodChannel: MethodChannel? = null
    private var pendingAlertPayload: Map<String, String>? = null
    private var pendingNotificationPermissionResult: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        applyLockScreenFlags()
        extractAlertFromIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        applyLockScreenFlags()
        val extracted = extractAlertFromIntent(intent)
        if (extracted != null) {
            methodChannel?.invokeMethod("onEmergencyAlert", extracted)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME)
        methodChannel = channel

        AsapAlarmHelper.onActiveAlertListener = { payload ->
            runOnUiThread {
                applyLockScreenFlags()
                methodChannel?.invokeMethod("onEmergencyAlert", payload)
            }
        }

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "startForegroundService" -> {
                    AsapForegroundService.start(this)
                    result.success(true)
                }

                "stopForegroundService" -> {
                    AsapForegroundService.stop(this)
                    result.success(true)
                }

                "requestNotificationPermission" -> {
                    handleNotificationPermissionRequest(result)
                }

                "canUseFullScreenIntent" -> {
                    result.success(AsapAlarmHelper.canUseFullScreenIntent(this))
                }

                "openFullScreenIntentSettings" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                        val settingsIntent = Intent(
                            Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT,
                            Uri.parse("package:$packageName")
                        )
                        startActivity(settingsIntent)
                    }
                    result.success(true)
                }

                "scheduleLockScreenAlarm" -> {
                    val delayMs = (call.argument<Number>("delayMs")?.toLong()) ?: 5000L
                    val payload = extractPayloadMap(call.arguments)
                    AsapAlarmHelper.scheduleDelayedEmergencyAlert(this, delayMs, payload)
                    result.success(true)
                }

                "triggerEmergencyAlarmNow" -> {
                    val payload = extractPayloadMap(call.arguments)
                    AsapAlarmHelper.triggerEmergencyAlert(this, payload)
                    result.success(true)
                }

                "silenceEmergencyAlarm" -> {
                    AsapAlarmHelper.stopAlarm(this)
                    result.success(true)
                }

                "getPendingEmergencyAlert" -> {
                    val payload = pendingAlertPayload
                    pendingAlertPayload = null
                    result.success(payload)
                }

                else -> result.notImplemented()
            }
        }
    }

    private fun handleNotificationPermissionRequest(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(true)
            return
        }

        val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.POST_NOTIFICATIONS
        ) == PackageManager.PERMISSION_GRANTED

        if (granted) {
            result.success(true)
            return
        }

        pendingNotificationPermissionResult = result
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQ_POST_NOTIFICATIONS
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_POST_NOTIFICATIONS) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            pendingNotificationPermissionResult?.success(granted)
            pendingNotificationPermissionResult = null
        }
    }

    private fun applyLockScreenFlags() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
                    WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
            )
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val keyguard = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
            if (keyguard.isKeyguardLocked) {
                keyguard.requestDismissKeyguard(this, null)
            }
        }
    }

    private fun extractAlertFromIntent(intent: Intent?): Map<String, String>? {
        if (intent == null || !intent.getBooleanExtra("asap_alert", false)) {
            return null
        }
        val map = mapOf(
            "incident_id" to (intent.getStringExtra("incident_id") ?: "INC_TEST"),
            "student_id" to (intent.getStringExtra("student_id") ?: "STU_101"),
            "haven_name" to (intent.getStringExtra("haven_name") ?: "24/7 Library Desk"),
            "distance_m" to (intent.getStringExtra("distance_m") ?: "116.4"),
            "visual_otp_color" to (intent.getStringExtra("visual_otp_color") ?: "#FFBF00"),
            "visual_otp_code" to (intent.getStringExtra("visual_otp_code") ?: "AMBER FALCON")
        )
        pendingAlertPayload = map
        intent.removeExtra("asap_alert")
        return map
    }

    @Suppress("UNCHECKED_CAST")
    private fun extractPayloadMap(arguments: Any?): Map<String, String> {
        val raw = arguments as? Map<String, Any?> ?: emptyMap()
        return mapOf(
            "incident_id" to (raw["incident_id"]?.toString() ?: "INC_TEST"),
            "student_id" to (raw["student_id"]?.toString() ?: "STU_101"),
            "haven_name" to (raw["haven_name"]?.toString() ?: "24/7 Library Desk"),
            "distance_m" to (raw["distance_m"]?.toString() ?: "116.4"),
            "visual_otp_color" to (raw["visual_otp_color"]?.toString() ?: "#FFBF00"),
            "visual_otp_code" to (raw["visual_otp_code"]?.toString() ?: "AMBER FALCON")
        )
    }

    override fun onDestroy() {
        AsapAlarmHelper.onActiveAlertListener = null
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL_NAME = "com.asap.mobile_app/emergency"
        private const val REQ_POST_NOTIFICATIONS = 4301
    }
}
