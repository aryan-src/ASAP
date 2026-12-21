package com.asap.guard

import android.util.Log
import com.google.firebase.messaging.RemoteMessage
import io.flutter.plugins.firebase.messaging.FlutterFirebaseMessagingService

/**
 * Handles high-priority data-only FCM messages natively so locked/terminated
 * Guard phones trigger or stop the native STREAM_ALARM service immediately.
 * Never logs raw coordinates or tokens.
 */
class AsapGuardMessagingService : FlutterFirebaseMessagingService() {

    override fun onMessageReceived(remoteMessage: RemoteMessage) {
        super.onMessageReceived(remoteMessage)

        val data = remoteMessage.data
        val msgType = data["type"]?.trim().orEmpty()
        val incidentId = data["incident_id"]?.trim().orEmpty()
        if (incidentId.isEmpty()) return

        when (msgType) {
            "ASAP_SOS" -> {
                if (!GuardAlarmForegroundService.isGuardLoggedIn(applicationContext)) {
                    Log.i(TAG, "Ignored ASAP_SOS push for $incidentId while logged out.")
                    return
                }
                Log.i(TAG, "Received ASAP_SOS wake push for $incidentId")
                val payload = mapOf(
                    "incident_id" to incidentId,
                    "student_id" to (data["student_id"] ?: "Student"),
                    "nearest_haven_name" to (data["nearest_haven_name"] ?: "Campus Security Dispatch"),
                    "location_status" to (data["location_status"] ?: "unavailable"),
                    "location_age_seconds" to (data["location_age_seconds"] ?: ""),
                    "location_summary" to (data["location_summary"] ?: "GPS unavailable"),
                    "visual_otp_code" to (data["visual_otp_code"] ?: ""),
                    "visual_otp_color" to (data["visual_otp_color"] ?: "#FFBF00"),
                    "is_duress" to (data["is_duress"] ?: "false"),
                )
                GuardAlarmForegroundService.startAlarm(applicationContext, payload)
            }

            "ASAP_INCIDENT_UPDATE" -> {
                val lifecycleState = data["lifecycle_state"]?.trim().orEmpty()
                val acknowledgedBy = data["acknowledged_by"]?.trim().orEmpty()
                if (lifecycleState.isNotEmpty() && lifecycleState != "triggered") {
                    Log.i(TAG, "Stopping alarm for $incidentId via ASAP_INCIDENT_UPDATE ($lifecycleState)")
                    GuardAlarmForegroundService.stopAlarm(
                        applicationContext,
                        incidentId = incidentId,
                        reason = "update:$lifecycleState:$acknowledgedBy",
                    )
                }
            }

            "ASAP_SOS_CANCELLED" -> {
                val studentId = data["student_id"]?.trim().orEmpty()
                Log.i(TAG, "Stopping alarm for $incidentId via ASAP_SOS_CANCELLED")
                GuardAlarmForegroundService.stopAlarm(
                    applicationContext,
                    incidentId = incidentId,
                    reason = "student_cancelled:$studentId",
                )
                if (GuardAlarmForegroundService.isGuardLoggedIn(applicationContext)) {
                    GuardAlarmForegroundService.recordCancelledNotice(
                        applicationContext,
                        incidentId = incidentId,
                        studentId = studentId,
                    )
                    GuardAlarmForegroundService.showCancelledNotification(
                        applicationContext,
                        incidentId = incidentId,
                        studentId = studentId,
                    )
                }
            }

            "ASAP_NEEDS_ADMIN_REVIEW" -> {
                if (!GuardAlarmForegroundService.isGuardLoggedIn(applicationContext)) {
                    Log.i(TAG, "Ignored ASAP_NEEDS_ADMIN_REVIEW for $incidentId while logged out.")
                    return
                }
                val studentId = data["student_id"]?.trim().orEmpty()
                val reason = data["reason"]?.trim().orEmpty()
                val detail = when (reason) {
                    "timeout" -> "Confirmation timed out — Admin review required ($studentId)"
                    "unacknowledged_timeout" -> "Unacknowledged within timeout — Respond now ($studentId)"
                    else -> "Student still needs help — Admin review required ($studentId)"
                }
                GuardAlarmForegroundService.showUrgentReviewNotification(
                    applicationContext,
                    incidentId = incidentId,
                    title = "Needs Admin Review: $incidentId",
                    body = detail,
                )
            }

            "ASAP_DURESS_ALERT" -> {
                if (!GuardAlarmForegroundService.isGuardLoggedIn(applicationContext)) {
                    Log.i(TAG, "Ignored ASAP_DURESS_ALERT for $incidentId while logged out.")
                    return
                }
                val studentId = data["student_id"]?.trim().orEmpty()
                GuardAlarmForegroundService.showUrgentReviewNotification(
                    applicationContext,
                    incidentId = incidentId,
                    title = "DURESS ALERT: $studentId",
                    body = "Covert duress PIN entered on $incidentId — Admin close only",
                )
            }
        }
    }

    companion object {
        private const val TAG = "AsapGuardFCM"
    }
}
