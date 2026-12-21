package com.asap.mobile_app

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat

internal data class StudentPushPolicy(
    val loggedIn: Boolean,
    val activeSos: Boolean,
    val stealthDuress: Boolean,
    val covertActive: Boolean,
    val pendingResolveConfirm: Boolean,
    val activeIncidentId: String,
    val covertIncidentId: String,
    val covertIncidentIds: Set<String> = emptySet(),
    val unsyncedDuressIds: Set<String> = emptySet(),
) {
    val shouldShowOverLockScreen: Boolean
        get() = (!stealthDuress && activeSos) || (!stealthDuress && pendingResolveConfirm)

    val hasUnsyncedDuress: Boolean
        get() = unsyncedDuressIds.isNotEmpty()
}

internal object AsapStudentState {
    private const val PREFS_NAME = "asap_student_prefs"
    private const val KEY_LOGGED_IN = "student_logged_in"
    private const val KEY_ACTIVE_SOS = "student_active_sos"
    private const val KEY_STEALTH_DURESS = "student_stealth_duress"
    private const val KEY_COVERT_ACTIVE = "student_covert_active"
    private const val KEY_PENDING_RESOLVE = "has_pending_resolve_confirm"
    private const val KEY_ACTIVE_INCIDENT_ID = "active_incident_id"
    private const val KEY_COVERT_INCIDENT_ID = "covert_incident_id"
    private const val KEY_COVERT_INCIDENT_IDS = "covert_incident_ids"
    private const val KEY_UNSYNCED_DURESS_IDS = "unsynced_duress_ids"
    private const val KEY_RESOLVE_INCIDENT_ID = "resolve_incident_id"
    private const val KEY_RESOLVE_REQUESTED_BY = "resolve_requested_by"
    private const val KEY_RESOLVE_REQUESTED_AT = "resolve_requested_at"
    private const val KEY_RESOLVE_EXPIRES_AT = "resolve_expires_at"
    private const val KEY_RESOLVE_OUTCOME = "resolve_outcome"
    private const val KEY_RESOLVE_NOTE = "resolve_note"
    private const val KEY_STATUS_INCIDENT_ID = "student_status_incident_id"
    private const val KEY_STATUS_LIFECYCLE = "student_status_lifecycle"
    private const val KEY_STATUS_MESSAGE = "student_status_message"
    private const val KEY_CLOSED_INCIDENT_ID = "pending_closed_incident_id"

    const val RESOLVE_CHANNEL_ID = "asap_student_resolve_requests"
    const val RESOLVE_NOTIFICATION_ID = 4201
    const val BOOT_RESUME_CHANNEL_ID = "asap_student_recovery"
    const val BOOT_RESUME_NOTIFICATION_ID = 4202
    const val STUDENT_STATUS_CHANNEL_ID = "asap_student_status"
    const val STUDENT_STATUS_NOTIFICATION_ID = 4203

    fun readPolicy(context: Context): StudentPushPolicy {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val rawSet = prefs.getStringSet(KEY_COVERT_INCIDENT_IDS, null)
            ?.map { it.trim() }
            ?.filter { it.isNotEmpty() }
            ?.toSet()
            ?: emptySet()
        val unsyncedSet = prefs.getStringSet(KEY_UNSYNCED_DURESS_IDS, null)
            ?.map { it.trim() }
            ?.filter { it.isNotEmpty() }
            ?.toSet()
            ?: emptySet()
        val legacyCovert = (prefs.getString(KEY_COVERT_INCIDENT_ID, "") ?: "").trim()
        val covertIds = if (legacyCovert.isNotEmpty()) rawSet + legacyCovert else rawSet
        val covertActive = prefs.getBoolean(KEY_COVERT_ACTIVE, false) || covertIds.isNotEmpty()
        return StudentPushPolicy(
            loggedIn = prefs.getBoolean(KEY_LOGGED_IN, false),
            activeSos = prefs.getBoolean(KEY_ACTIVE_SOS, false),
            stealthDuress = prefs.getBoolean(KEY_STEALTH_DURESS, false),
            covertActive = covertActive,
            pendingResolveConfirm = prefs.getBoolean(KEY_PENDING_RESOLVE, false),
            activeIncidentId = prefs.getString(KEY_ACTIVE_INCIDENT_ID, "") ?: "",
            covertIncidentId = covertIds.firstOrNull() ?: legacyCovert,
            covertIncidentIds = covertIds,
            unsyncedDuressIds = unsyncedSet,
        )
    }

    fun updatePolicy(
        context: Context,
        loggedIn: Boolean,
        activeSos: Boolean,
        stealthDuress: Boolean,
        covertActive: Boolean,
        pendingResolveConfirm: Boolean,
        activeIncidentId: String?,
        covertIncidentId: String?,
        covertIncidentIds: List<String>? = null,
        unsyncedDuressIds: List<String>? = null,
    ) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val cleanedIds = mutableSetOf<String>()
        if (covertIncidentIds != null) {
            covertIncidentIds.map { it.trim() }.filter { it.isNotEmpty() }.forEach { cleanedIds.add(it) }
        }
        val legacyId = covertIncidentId?.trim() ?: ""
        if (cleanedIds.isEmpty() && legacyId.isNotEmpty()) {
            cleanedIds.add(legacyId)
        }
        val cleanedUnsynced = unsyncedDuressIds
            ?.map { it.trim() }
            ?.filter { it.isNotEmpty() }
            ?.toSet()
            ?: emptySet()
        prefs.edit()
            .putBoolean(KEY_LOGGED_IN, loggedIn)
            .putBoolean(KEY_ACTIVE_SOS, activeSos)
            .putBoolean(KEY_STEALTH_DURESS, stealthDuress)
            .putBoolean(KEY_COVERT_ACTIVE, covertActive || cleanedIds.isNotEmpty())
            .putBoolean(KEY_PENDING_RESOLVE, pendingResolveConfirm)
            .putString(KEY_ACTIVE_INCIDENT_ID, activeIncidentId?.trim() ?: "")
            .putString(KEY_COVERT_INCIDENT_ID, cleanedIds.firstOrNull() ?: "")
            .putStringSet(KEY_COVERT_INCIDENT_IDS, HashSet(cleanedIds))
            .putStringSet(KEY_UNSYNCED_DURESS_IDS, HashSet(cleanedUnsynced))
            .apply()
        if (stealthDuress || !loggedIn) {
            clearStudentStatusAndNotification(context)
        }
    }

    fun lifecycleRank(lifecycleState: String?): Int {
        return when (lifecycleState?.trim()?.lowercase()) {
            "triggered" -> 1
            "acknowledged" -> 2
            "responding" -> 3
            "resolved" -> 4
            else -> 0
        }
    }

    fun statusMessageForLifecycle(lifecycleState: String?, fallback: String? = null): String? {
        return when (lifecycleState?.trim()?.lowercase()) {
            "triggered" -> "Alert sent"
            "acknowledged" -> "Guard has seen your alert"
            "responding" -> "Guard is on the way"
            "resolved" -> "Resolved"
            else -> fallback?.trim()?.takeIf { it.isNotEmpty() }
        }
    }

    fun recordStudentStatus(
        context: Context,
        incidentId: String,
        lifecycleState: String,
        statusMessage: String? = null,
    ): Boolean {
        val cleanedInc = incidentId.trim()
        val cleanedState = lifecycleState.trim().lowercase()
        val resolvedMsg = statusMessageForLifecycle(cleanedState, statusMessage)
        if (cleanedInc.isEmpty() || cleanedInc.startsWith("OFFLINE_") || resolvedMsg == null) {
            return false
        }
        val policy = readPolicy(context)
        if (!policy.loggedIn || policy.stealthDuress || policy.covertIncidentIds.contains(cleanedInc)) {
            clearStudentStatusAndNotification(context)
            return false
        }
        if (cleanedState != "resolved") {
            if (!policy.activeSos || (policy.activeIncidentId.isNotEmpty() && policy.activeIncidentId != cleanedInc)) {
                return false
            }
        }
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val existingInc = (prefs.getString(KEY_STATUS_INCIDENT_ID, "") ?: "").trim()
        val existingState = (prefs.getString(KEY_STATUS_LIFECYCLE, "") ?: "").trim()
        if (existingInc == cleanedInc && lifecycleRank(cleanedState) < lifecycleRank(existingState)) {
            return false
        }
        prefs.edit()
            .putString(KEY_STATUS_INCIDENT_ID, cleanedInc)
            .putString(KEY_STATUS_LIFECYCLE, cleanedState)
            .putString(KEY_STATUS_MESSAGE, resolvedMsg)
            .apply()
        showStudentStatusNotification(context, cleanedState, resolvedMsg)
        return true
    }

    fun readPendingStatusEvent(context: Context): Map<String, String>? {
        val policy = readPolicy(context)
        if (!policy.loggedIn || policy.stealthDuress) {
            return null
        }
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val incId = (prefs.getString(KEY_STATUS_INCIDENT_ID, "") ?: "").trim()
        val state = (prefs.getString(KEY_STATUS_LIFECYCLE, "") ?: "").trim()
        val msg = (prefs.getString(KEY_STATUS_MESSAGE, "") ?: "").trim()
        if (incId.isEmpty() || state.isEmpty() || msg.isEmpty() || policy.covertIncidentIds.contains(incId)) {
            return null
        }
        return mapOf(
            "incident_id" to incId,
            "lifecycle_state" to state,
            "status_message" to msg,
        )
    }

    fun recordClosedByServer(context: Context, incidentId: String) {
        val cleanedInc = incidentId.trim()
        if (cleanedInc.isEmpty()) return
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit()
            .putString(KEY_CLOSED_INCIDENT_ID, cleanedInc)
            .putString(KEY_STATUS_INCIDENT_ID, cleanedInc)
            .putString(KEY_STATUS_LIFECYCLE, "resolved")
            .putString(KEY_STATUS_MESSAGE, "Resolved")
            .apply()
        showStudentStatusNotification(context, "resolved", "Resolved")
    }

    fun consumePendingClosedIncident(context: Context, incidentId: String?): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val closedId = (prefs.getString(KEY_CLOSED_INCIDENT_ID, "") ?: "").trim()
        if (closedId.isEmpty()) return false
        val target = incidentId?.trim() ?: ""
        if (target.isEmpty() || target == closedId) {
            prefs.edit().remove(KEY_CLOSED_INCIDENT_ID).apply()
            return true
        }
        return false
    }

    fun clearStudentStatusAndNotification(context: Context) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit()
            .remove(KEY_STATUS_INCIDENT_ID)
            .remove(KEY_STATUS_LIFECYCLE)
            .remove(KEY_STATUS_MESSAGE)
            .remove(KEY_CLOSED_INCIDENT_ID)
            .apply()
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.cancel(STUDENT_STATUS_NOTIFICATION_ID)
    }

    private fun showStudentStatusNotification(
        context: Context,
        lifecycleState: String,
        statusMessage: String,
    ) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                STUDENT_STATUS_CHANNEL_ID,
                "ASAP SOS Status",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "Silent server-confirmed status updates for active SOS."
                enableVibration(false)
                setSound(null, null)
                lockscreenVisibility = android.app.Notification.VISIBILITY_PRIVATE
            }
            manager.createNotificationChannel(channel)
        }

        val launchIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingIntent = PendingIntent.getActivity(
            context,
            STUDENT_STATUS_NOTIFICATION_ID,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val publicFallback = NotificationCompat.Builder(context, STUDENT_STATUS_CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle("ASAP")
            .setContentText("Status update")
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setSilent(true)
            .build()

        val isResolved = lifecycleState == "resolved"
        val notification = NotificationCompat.Builder(context, STUDENT_STATUS_CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle("ASAP SOS Status")
            .setContentText(statusMessage)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setSilent(true)
            .setDefaults(0)
            .setSound(null)
            .setVibrate(null)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_STATUS)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPublicVersion(publicFallback)
            .setOngoing(!isResolved)
            .setAutoCancel(isResolved)
            .setContentIntent(pendingIntent)
            .build()

        manager.notify(STUDENT_STATUS_NOTIFICATION_ID, notification)
    }

    fun recordPendingResolveRequest(
        context: Context,
        incidentId: String,
        requestedBy: String,
        requestedAt: String,
        expiresAt: String,
        outcome: String,
        note: String,
    ) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit()
            .putBoolean(KEY_PENDING_RESOLVE, true)
            .putString(KEY_RESOLVE_INCIDENT_ID, incidentId)
            .putString(KEY_RESOLVE_REQUESTED_BY, requestedBy)
            .putString(KEY_RESOLVE_REQUESTED_AT, requestedAt)
            .putString(KEY_RESOLVE_EXPIRES_AT, expiresAt)
            .putString(KEY_RESOLVE_OUTCOME, outcome)
            .putString(KEY_RESOLVE_NOTE, note)
            .apply()
    }

    fun consumePendingResolveRequest(context: Context): Map<String, String>? {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val hasPending = prefs.getBoolean(KEY_PENDING_RESOLVE, false)
        val incidentId = prefs.getString(KEY_RESOLVE_INCIDENT_ID, "") ?: ""
        if (!hasPending || incidentId.isEmpty()) {
            return null
        }
        val map = mapOf(
            "incident_id" to incidentId,
            "requested_by" to (prefs.getString(KEY_RESOLVE_REQUESTED_BY, "") ?: ""),
            "requested_at" to (prefs.getString(KEY_RESOLVE_REQUESTED_AT, "") ?: ""),
            "expires_at" to (prefs.getString(KEY_RESOLVE_EXPIRES_AT, "") ?: ""),
            "outcome" to (prefs.getString(KEY_RESOLVE_OUTCOME, "") ?: ""),
            "note" to (prefs.getString(KEY_RESOLVE_NOTE, "") ?: ""),
        )
        clearPendingResolveRequest(context)
        return map
    }

    fun clearPendingResolveRequest(context: Context) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit()
            .putBoolean(KEY_PENDING_RESOLVE, false)
            .remove(KEY_RESOLVE_INCIDENT_ID)
            .remove(KEY_RESOLVE_REQUESTED_BY)
            .remove(KEY_RESOLVE_REQUESTED_AT)
            .remove(KEY_RESOLVE_EXPIRES_AT)
            .remove(KEY_RESOLVE_OUTCOME)
            .remove(KEY_RESOLVE_NOTE)
            .apply()
    }

    fun markClosedIncident(context: Context, incidentId: String) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val policy = readPolicy(context)
        val cleanedId = incidentId.trim()
        val pendingResolveInc = (prefs.getString(KEY_RESOLVE_INCIDENT_ID, "") ?: "").trim()

        if (cleanedId.isEmpty() ||
            cleanedId == policy.activeIncidentId ||
            cleanedId == pendingResolveInc
        ) {
            clearPendingResolveRequest(context)
        }

        val editor = prefs.edit()
        var remainingCovert = policy.covertIncidentIds
        if (cleanedId.isNotEmpty() && remainingCovert.contains(cleanedId)) {
            remainingCovert = remainingCovert - cleanedId
            editor
                .putBoolean(KEY_COVERT_ACTIVE, remainingCovert.isNotEmpty())
                .putString(KEY_COVERT_INCIDENT_ID, remainingCovert.firstOrNull() ?: "")
                .putStringSet(KEY_COVERT_INCIDENT_IDS, HashSet(remainingCovert))
        } else if (cleanedId.isEmpty() && remainingCovert.size <= 1) {
            remainingCovert = emptySet()
            editor
                .putBoolean(KEY_COVERT_ACTIVE, false)
                .putString(KEY_COVERT_INCIDENT_ID, "")
                .putStringSet(KEY_COVERT_INCIDENT_IDS, HashSet())
        }

        val closingPrimary =
            (cleanedId.isNotEmpty() && policy.activeIncidentId == cleanedId) ||
                (cleanedId.isEmpty() && remainingCovert.isEmpty()) ||
                (policy.activeSos && policy.activeIncidentId.isEmpty() && remainingCovert.isEmpty())
        if (closingPrimary) {
            editor
                .putBoolean(KEY_ACTIVE_SOS, false)
                .putBoolean(KEY_STEALTH_DURESS, false)
                .putString(KEY_ACTIVE_INCIDENT_ID, "")
        }
        editor.apply()
    }

    fun showResolveRequestNotification(
        context: Context,
        incidentId: String,
        requestedBy: String,
        requestedAt: String,
        expiresAt: String,
        outcome: String,
        note: String,
    ) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                RESOLVE_CHANNEL_ID,
                "ASAP Safety Confirmations",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Safety confirmation requests from campus responders during an active SOS."
                enableVibration(true)
            }
            manager.createNotificationChannel(channel)
        }

        val launchIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra("asap_resolve_request", true)
            putExtra("incident_id", incidentId)
            putExtra("requested_by", requestedBy)
            putExtra("requested_at", requestedAt)
            putExtra("expires_at", expiresAt)
            putExtra("outcome", outcome)
            putExtra("note", note)
        }
        val pendingIntent = PendingIntent.getActivity(
            context,
            RESOLVE_NOTIFICATION_ID,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = NotificationCompat.Builder(context, RESOLVE_CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentTitle("ASAP Safety Confirmation Requested")
            .setContentText("Tap to confirm you are safe or keep your SOS active.")
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_ALARM)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)

        if (AsapAlarmHelper.canUseFullScreenIntent(context)) {
            builder.setFullScreenIntent(pendingIntent, true)
        }

        manager.notify(RESOLVE_NOTIFICATION_ID, builder.build())
    }

    fun cancelResolveRequestNotification(context: Context) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.cancel(RESOLVE_NOTIFICATION_ID)
    }

    fun showBootResumeNotification(context: Context) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                BOOT_RESUME_CHANNEL_ID,
                "ASAP Emergency Recovery",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Prompts to resume an active non-duress SOS after device restart."
            }
            manager.createNotificationChannel(channel)
        }

        val launchIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingIntent = PendingIntent.getActivity(
            context,
            BOOT_RESUME_NOTIFICATION_ID,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val notification = NotificationCompat.Builder(context, BOOT_RESUME_CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentTitle("ASAP SOS Active — Tap to Resume")
            .setContentText("Open ASAP to resume emergency recording and sync after restart.")
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_STATUS)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)
            .build()

        manager.notify(BOOT_RESUME_NOTIFICATION_ID, notification)
    }
}
