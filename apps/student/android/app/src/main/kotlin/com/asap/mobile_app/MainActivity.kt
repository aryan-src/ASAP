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
    private var pendingResolvePayload: Map<String, String>? = null
    private var pendingNotificationPermissionResult: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val hasResolveLaunch = extractResolveRequestFromIntent(intent)
        applyLockScreenFlags(wakeScreenOn = hasResolveLaunch)
        extractAlertFromIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val hasResolveLaunch = extractResolveRequestFromIntent(intent)
        applyLockScreenFlags(wakeScreenOn = hasResolveLaunch)
        val resolvePayload = pendingResolvePayload
        if (hasResolveLaunch && resolvePayload != null) {
            pendingResolvePayload = null
            methodChannel?.invokeMethod("onResolveRequest", resolvePayload)
        }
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
                applyLockScreenFlags(wakeScreenOn = false)
                methodChannel?.invokeMethod("onEmergencyAlert", payload)
            }
        }

        AsapFirebaseMessagingService.onResolveRequestListener = { payload ->
            runOnUiThread {
                applyLockScreenFlags(wakeScreenOn = true)
                methodChannel?.invokeMethod("onResolveRequest", payload)
            }
        }

        AsapFirebaseMessagingService.onStatusUpdatedListener = { payload ->
            runOnUiThread {
                methodChannel?.invokeMethod("onStudentStatus", payload)
            }
        }

        AsapFirebaseMessagingService.onSosClosedListener = { incidentId, isDuress ->
            runOnUiThread {
                applyLockScreenFlags(wakeScreenOn = false)
                methodChannel?.invokeMethod(
                    "onSosClosed",
                    mapOf(
                        "incident_id" to incidentId,
                        "is_duress" to isDuress,
                    ),
                )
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

                "syncStudentPushState" -> {
                    val loggedIn = call.argument<Boolean>("logged_in") ?: false
                    val activeSos = call.argument<Boolean>("active_sos") ?: false
                    val stealthDuress = call.argument<Boolean>("stealth_duress") ?: false
                    val covertActive = call.argument<Boolean>("covert_active") ?: false
                    val pendingResolve = call.argument<Boolean>("pending_resolve_confirm") ?: false
                    val activeIncidentId = call.argument<String>("active_incident_id")
                    val covertIncidentId = call.argument<String>("covert_incident_id")
                    val covertIncidentIds = call.argument<List<String>>("covert_incident_ids")
                    val unsyncedDuressIds = call.argument<List<String>>("unsynced_duress_ids")
                    val wakeScreen = call.argument<Boolean>("wake_screen") ?: false
                    AsapStudentState.updatePolicy(
                        this,
                        loggedIn = loggedIn,
                        activeSos = activeSos,
                        stealthDuress = stealthDuress,
                        covertActive = covertActive,
                        pendingResolveConfirm = pendingResolve,
                        activeIncidentId = activeIncidentId,
                        covertIncidentId = covertIncidentId,
                        covertIncidentIds = covertIncidentIds,
                        unsyncedDuressIds = unsyncedDuressIds,
                    )
                    if (!pendingResolve || stealthDuress || !loggedIn) {
                        AsapStudentState.cancelResolveRequestNotification(this)
                    }
                    runOnUiThread {
                        applyLockScreenFlags(wakeScreenOn = wakeScreen)
                    }
                    result.success(true)
                }

                "setLockScreenEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    val wakeScreen = call.argument<Boolean>("wake_screen") ?: false
                    runOnUiThread {
                        val policy = AsapStudentState.readPolicy(this)
                        applyLockScreenMode(
                            allowed = enabled && policy.shouldShowOverLockScreen,
                            wakeScreenOn = wakeScreen,
                        )
                    }
                    result.success(true)
                }

                "consumePendingResolveRequest" -> {
                    val payload = pendingResolvePayload ?: AsapStudentState.consumePendingResolveRequest(this)
                    pendingResolvePayload = null
                    AsapStudentState.clearPendingResolveRequest(this)
                    result.success(payload)
                }

                "cancelResolveRequestNotification" -> {
                    AsapStudentState.clearPendingResolveRequest(this)
                    AsapStudentState.cancelResolveRequestNotification(this)
                    runOnUiThread {
                        applyLockScreenFlags(wakeScreenOn = false)
                    }
                    result.success(true)
                }

                "syncStudentStatusNotification" -> {
                    val incidentId = call.argument<String>("incident_id") ?: ""
                    val lifecycleState = call.argument<String>("lifecycle_state") ?: ""
                    val statusMessage = call.argument<String>("status_message")
                    val shown = AsapStudentState.recordStudentStatus(
                        this,
                        incidentId = incidentId,
                        lifecycleState = lifecycleState,
                        statusMessage = statusMessage,
                    )
                    result.success(shown)
                }

                "clearStudentStatusNotification" -> {
                    AsapStudentState.clearStudentStatusAndNotification(this)
                    result.success(true)
                }

                "consumePendingStatusEvent" -> {
                    result.success(AsapStudentState.readPendingStatusEvent(this))
                }

                "consumePendingClosedIncident" -> {
                    val incidentId = call.argument<String>("incident_id")
                    result.success(AsapStudentState.consumePendingClosedIncident(this, incidentId))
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

    private fun applyLockScreenFlags(wakeScreenOn: Boolean = false) {
        val policy = AsapStudentState.readPolicy(this)
        applyLockScreenMode(
            allowed = policy.shouldShowOverLockScreen,
            wakeScreenOn = wakeScreenOn && policy.shouldShowOverLockScreen,
        )
    }

    private fun applyLockScreenMode(allowed: Boolean, wakeScreenOn: Boolean) {
        if (allowed) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                setShowWhenLocked(true)
                setTurnScreenOn(wakeScreenOn)
            } else {
                @Suppress("DEPRECATION")
                val flags = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON or
                    if (wakeScreenOn) WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON else 0
                @Suppress("DEPRECATION")
                window.addFlags(flags)
            }

            if (wakeScreenOn && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val keyguard = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
                if (keyguard.isKeyguardLocked) {
                    keyguard.requestDismissKeyguard(this, null)
                }
            }
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                setShowWhenLocked(false)
                setTurnScreenOn(false)
            } else {
                @Suppress("DEPRECATION")
                window.clearFlags(
                    WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                        WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
                        WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                )
            }
        }
    }

    private fun extractResolveRequestFromIntent(intent: Intent?): Boolean {
        if (intent == null || !intent.getBooleanExtra("asap_resolve_request", false)) {
            return false
        }
        intent.removeExtra("asap_resolve_request")
        val policy = AsapStudentState.readPolicy(this)
        if (!policy.loggedIn || policy.stealthDuress) {
            return false
        }
        val incidentId = intent.getStringExtra("incident_id") ?: ""
        if (incidentId.isEmpty() || policy.covertIncidentIds.contains(incidentId)) {
            return false
        }
        if (policy.activeIncidentId.isNotEmpty() && policy.activeIncidentId != incidentId) {
            return false
        }
        val requestedBy = intent.getStringExtra("requested_by") ?: ""
        val requestedAt = intent.getStringExtra("requested_at") ?: ""
        val expiresAt = intent.getStringExtra("expires_at") ?: ""
        val outcome = intent.getStringExtra("outcome") ?: ""
        val note = intent.getStringExtra("note") ?: ""
        pendingResolvePayload = mapOf(
            "incident_id" to incidentId,
            "requested_by" to requestedBy,
            "requested_at" to requestedAt,
            "expires_at" to expiresAt,
            "outcome" to outcome,
            "note" to note,
        )
        AsapStudentState.recordPendingResolveRequest(
            this,
            incidentId = incidentId,
            requestedBy = requestedBy,
            requestedAt = requestedAt,
            expiresAt = expiresAt,
            outcome = outcome,
            note = note,
        )
        return true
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
        AsapFirebaseMessagingService.onResolveRequestListener = null
        AsapFirebaseMessagingService.onStatusUpdatedListener = null
        AsapFirebaseMessagingService.onSosClosedListener = null
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL_NAME = "com.asap.mobile_app/emergency"
        private const val REQ_POST_NOTIFICATIONS = 4301
    }
}
