package com.asap.mobile_app

import android.util.Log
import com.google.firebase.messaging.RemoteMessage
import io.flutter.plugins.firebase.messaging.FlutterFirebaseMessagingService

class AsapFirebaseMessagingService : FlutterFirebaseMessagingService() {

    companion object {
        var onResolveRequestListener: ((Map<String, String>) -> Unit)? = null
        var onStatusUpdatedListener: ((Map<String, String>) -> Unit)? = null
        var onSosClosedListener: ((String, Boolean) -> Unit)? = null
    }

    override fun onMessageReceived(remoteMessage: RemoteMessage) {
        super.onMessageReceived(remoteMessage)

        val data = remoteMessage.data
        val type = data["type"] ?: return
        val incidentId = data["incident_id"]?.trim() ?: ""

        when (type) {
            "ASAP_RESOLVE_REQUEST" -> {
                val policy = AsapStudentState.readPolicy(applicationContext)
                if (!policy.loggedIn || policy.stealthDuress) {
                    Log.i(
                        "AsapFirebaseMsg",
                        "Ignoring ASAP_RESOLVE_REQUEST for $incidentId due to loggedOut/duress policy",
                    )
                    return
                }
                if (incidentId.isNotEmpty() && policy.covertIncidentIds.contains(incidentId)) {
                    Log.i(
                        "AsapFirebaseMsg",
                        "Ignoring ASAP_RESOLVE_REQUEST for covert incident $incidentId",
                    )
                    return
                }
                if (incidentId.isEmpty() && policy.covertActive && !policy.activeSos) {
                    return
                }
                if (policy.activeIncidentId.isNotEmpty() &&
                    incidentId.isNotEmpty() &&
                    policy.activeIncidentId != incidentId
                ) {
                    Log.i(
                        "AsapFirebaseMsg",
                        "Ignoring ASAP_RESOLVE_REQUEST for non-active incident $incidentId",
                    )
                    return
                }
                val requestedBy = data["requested_by"] ?: ""
                val requestedAt = data["requested_at"] ?: ""
                val expiresAt = data["expires_at"] ?: ""
                val outcome = data["outcome"] ?: ""
                val note = data["note"] ?: ""
                val payload = mapOf(
                    "incident_id" to incidentId,
                    "requested_by" to requestedBy,
                    "requested_at" to requestedAt,
                    "expires_at" to expiresAt,
                    "outcome" to outcome,
                    "note" to note,
                )
                AsapStudentState.recordPendingResolveRequest(
                    applicationContext,
                    incidentId = incidentId,
                    requestedBy = requestedBy,
                    requestedAt = requestedAt,
                    expiresAt = expiresAt,
                    outcome = outcome,
                    note = note,
                )
                AsapStudentState.showResolveRequestNotification(
                    applicationContext,
                    incidentId = incidentId,
                    requestedBy = requestedBy,
                    requestedAt = requestedAt,
                    expiresAt = expiresAt,
                    outcome = outcome,
                    note = note,
                )
                onResolveRequestListener?.invoke(payload)
            }

            "ASAP_STUDENT_STATUS" -> {
                val lifecycleState = data["lifecycle_state"]?.trim().orEmpty()
                val statusMessage = data["status_message"]?.trim().orEmpty()
                val timestamp = data["timestamp"]?.trim().orEmpty()
                val recorded = AsapStudentState.recordStudentStatus(
                    applicationContext,
                    incidentId = incidentId,
                    lifecycleState = lifecycleState,
                    statusMessage = statusMessage,
                )
                if (recorded) {
                    val payload = mapOf(
                        "incident_id" to incidentId,
                        "lifecycle_state" to lifecycleState,
                        "status_message" to (AsapStudentState.statusMessageForLifecycle(lifecycleState, statusMessage) ?: statusMessage),
                        "timestamp" to timestamp,
                    )
                    onStatusUpdatedListener?.invoke(payload)
                }
            }

            "ASAP_SOS_CLOSED" -> {
                val prePolicy = AsapStudentState.readPolicy(applicationContext)
                val isBlockedByUnsyncedDuress = prePolicy.hasUnsyncedDuress && (
                    incidentId.isEmpty() ||
                        prePolicy.unsyncedDuressIds.contains(incidentId) ||
                        (prePolicy.activeIncidentId.isNotEmpty() &&
                            prePolicy.unsyncedDuressIds.contains(prePolicy.activeIncidentId)) ||
                        prePolicy.covertIncidentIds.any { prePolicy.unsyncedDuressIds.contains(it) }
                    )
                if (isBlockedByUnsyncedDuress) {
                    Log.i(
                        "AsapFirebaseMsg",
                        "Deferred ASAP_SOS_CLOSED for $incidentId while offline duress proof is queued",
                    )
                    AsapStudentState.clearStudentStatusAndNotification(applicationContext)
                    return
                }
                val payloadDuress = data["is_duress"]?.trim()?.lowercase() == "true"
                val isPrimaryNonDuress =
                    !payloadDuress &&
                        prePolicy.loggedIn &&
                        prePolicy.activeSos &&
                        !prePolicy.stealthDuress &&
                        !prePolicy.covertIncidentIds.contains(incidentId) &&
                        (prePolicy.activeIncidentId.isEmpty() || prePolicy.activeIncidentId == incidentId)

                Log.i("AsapFirebaseMsg", "Received ASAP_SOS_CLOSED for $incidentId")
                AsapStudentState.markClosedIncident(applicationContext, incidentId)
                val remaining = AsapStudentState.readPolicy(applicationContext)
                if (!remaining.pendingResolveConfirm) {
                    AsapStudentState.cancelResolveRequestNotification(applicationContext)
                }
                if (isPrimaryNonDuress) {
                    AsapStudentState.recordClosedByServer(applicationContext, incidentId)
                } else {
                    AsapStudentState.clearStudentStatusAndNotification(applicationContext)
                }
                if (!remaining.activeSos && !remaining.covertActive) {
                    AsapForegroundService.stop(applicationContext)
                }
                onSosClosedListener?.invoke(incidentId, payloadDuress || prePolicy.stealthDuress)
            }
        }
    }
}
