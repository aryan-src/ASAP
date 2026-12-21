package com.asap.mobile_app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * After device reboot or app upgrade, Android 14+ blocks starting microphone or
 * location foreground services from background receivers. For an active non-duress
 * SOS, post a tap-to-resume notification; under stealth duress or idle/logged-out
 * state, remain completely silent until the user opens the app.
 */
class AsapBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != Intent.ACTION_MY_PACKAGE_REPLACED
        ) {
            return
        }

        val policy = AsapStudentState.readPolicy(context)
        if (policy.loggedIn && policy.activeSos && !policy.stealthDuress) {
            AsapStudentState.showBootResumeNotification(context)
        }
    }
}
