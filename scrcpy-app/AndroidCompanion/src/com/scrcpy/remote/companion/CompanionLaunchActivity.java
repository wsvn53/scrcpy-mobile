package com.scrcpy.remote.companion;

import android.app.Activity;
import android.content.Intent;
import android.os.Build;
import android.os.Bundle;

/**
 * Invisible zero-UI trampoline Activity used ONLY if an OEM restricts direct
 * `am start-foreground-service` from ADB shell. Immediately starts `CompanionService`
 * and calls `finish()` so the Android phone screen stays clean.
 */
public final class CompanionLaunchActivity extends Activity {
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        try {
            Intent svc = new Intent(this, CompanionService.class);
            if (Build.VERSION.SDK_INT >= 26) {
                startForegroundService(svc);
            } else {
                startService(svc);
            }
        } catch (Throwable ignored) {}
        finish();
        overridePendingTransition(0, 0);
    }
}
