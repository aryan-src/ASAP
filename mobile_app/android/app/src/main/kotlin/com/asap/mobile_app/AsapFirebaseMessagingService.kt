package com.asap.mobile_app

import android.util.Log
import com.google.firebase.messaging.RemoteMessage
import io.flutter.plugins.firebase.messaging.FlutterFirebaseMessagingService

class AsapFirebaseMessagingService : FlutterFirebaseMessagingService() {

    override fun onMessageReceived(remoteMessage: RemoteMessage) {
        super.onMessageReceived(remoteMessage)

        val data = remoteMessage.data
        if (data["type"] == "ASAP_SOS") {
            val incidentId = data["incident_id"] ?: "INC_LIVE"
            Log.i("AsapFirebaseMsg", "Received high-priority ASAP_SOS wake push for $incidentId")
            val payload = mapOf(
                "incident_id" to incidentId,
                "student_id" to (data["student_id"] ?: "STU_101"),
                "haven_name" to (data["nearest_haven_name"] ?: "Campus Security Dispatch"),
                "distance_m" to (data["distance_m"] ?: "0"),
                "visual_otp_color" to (data["visual_otp_color"] ?: "#FFBF00"),
                "visual_otp_code" to (data["visual_otp_code"] ?: "AMBER FALCON")
            )
            AsapAlarmHelper.triggerEmergencyAlert(applicationContext, payload)
        }
    }
}
