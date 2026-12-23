package com.asap.guard

import android.os.Bundle

/**
 * Dedicated full-screen locked-screen alarm activity launched exclusively via
 * GuardAlarmForegroundService's full-screen intent while an unacknowledged
 * SOS alarm is active. Keeping android:showWhenLocked / android:turnScreenOn
 * isolated to this non-exported activity prevents idle MainActivity launches
 * from waking or occluding a locked screen without an active alarm.
 */
class GuardAlarmActivity : MainActivity() {
    override val isAlarmOverlayActivity: Boolean = true

    override fun onCreate(savedInstanceState: Bundle?) {
        if (!hasVisibleAlarmOverlay()) {
            updateLockScreenFlags(active = false, keepShowWhenLocked = false)
            super.onCreate(savedInstanceState)
            finish()
            return
        }
        super.onCreate(savedInstanceState)
    }
}
