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
) {
    val shouldShowOverLockScreen: Boolean
        get() = (!stealthDuress && activeSos) || (!stealthDuress && pendingResolveConfirm)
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
    private const val KEY_RESOLVE_INCIDENT_ID = "resolve_incident_id"
    private const val KEY_RESOLVE_REQUESTED_BY = "resolve_requested_by"
    private const val KEY_RESOLVE_REQUESTED_AT = "resolve_requested_at"
    private const val KEY_RESOLVE_EXPIRES_AT = "resolve_expires_at"
    private const val KEY_RESOLVE_OUTCOME = "resolve_outcome"
    private const val KEY_RESOLVE_NOTE = "resolve_note"

    const val RESOLVE_CHANNEL_ID = "asap_student_resolve_requests"
    const val RESOLVE_NOTIFICATION_ID = 4201
    const val BOOT_RESUME_CHANNEL_ID = "asap_student_recovery"
    const val BOOT_RESUME_NOTIFICATION_ID = 4202

    fun readPolicy(context: Context): StudentPushPolicy {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val rawSet = prefs.getStringSet(KEY_COVERT_INCIDENT_IDS, null)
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
        prefs.edit()
            .putBoolean(KEY_LOGGED_IN, loggedIn)
            .putBoolean(KEY_ACTIVE_SOS, activeSos)
            .putBoolean(KEY_STEALTH_DURESS, stealthDuress)
            .putBoolean(KEY_COVERT_ACTIVE, covertActive || cleanedIds.isNotEmpty())
            .putBoolean(KEY_PENDING_RESOLVE, pendingResolveConfirm)
            .putString(KEY_ACTIVE_INCIDENT_ID, activeIncidentId?.trim() ?: "")
            .putString(KEY_COVERT_INCIDENT_ID, cleanedIds.firstOrNull() ?: "")
            .putStringSet(KEY_COVERT_INCIDENT_IDS, HashSet(cleanedIds))
            .apply()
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
