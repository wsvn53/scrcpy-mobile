package com.scrcpy.remote.companion;

import android.app.NotificationManager;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.media.AudioManager;
import android.net.wifi.WifiInfo;
import android.net.wifi.WifiManager;
import android.os.BatteryManager;
import android.os.Build;
import android.os.PowerManager;
import android.provider.Settings;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.List;
import java.util.Locale;

/**
 * Pure Java 8 + Android SDK (API 24..34) telemetry, volume, permission, notification,
 * and media JSON serializer using built-in `org.json`. Zero external dependencies.
 * Designed to be copied directly into `scrcpy-android-cam` later.
 */
public final class CompanionTelemetryCollector {

    private static final String[] VOLUME_STREAM_NAMES = new String[]{
            "music", "ring", "notification", "alarm"
    };
    private static final int[] VOLUME_STREAM_TYPES = new int[]{
            AudioManager.STREAM_MUSIC,
            AudioManager.STREAM_RING,
            AudioManager.STREAM_NOTIFICATION,
            AudioManager.STREAM_ALARM
    };

    private CompanionTelemetryCollector() {}

    public static String buildTelemetryJson(Context context) {
        JSONObject root = new JSONObject();
        try {
            root.put("type", "telemetry");
            root.put("battery", collectBattery(context));
            root.put("states", collectStates(context));
            root.put("volumes", collectVolumes(context));
        } catch (Throwable ignored) {}
        return root.toString();
    }

    public static boolean setStreamVolume(Context context, String streamName, int value) {
        if (context == null || streamName == null) return false;
        int streamType = resolveStreamType(streamName);
        if (streamType == Integer.MIN_VALUE) return false;
        try {
            AudioManager am = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
            if (am == null) return false;
            int max = am.getStreamMaxVolume(streamType);
            int min = 0;
            if (Build.VERSION.SDK_INT >= 28) {
                try {
                    min = am.getStreamMinVolume(streamType);
                } catch (Throwable ignored) {}
            }
            int clamped = Math.max(min, Math.min(max, value));
            am.setStreamVolume(streamType, clamped, 0);
            return true;
        } catch (Throwable ignored) {
            return false;
        }
    }

    public static String buildPermissionsJson(Context context) {
        JSONObject root = new JSONObject();
        boolean notifListener = false;
        boolean postNotifs = true;
        try {
            notifListener = CompanionNotificationListener.isNotificationAccessEnabled(context);
        } catch (Throwable ignored) {}

        try {
            if (context != null) {
                if (Build.VERSION.SDK_INT >= 33) {
                    postNotifs = context.checkSelfPermission("android.permission.POST_NOTIFICATIONS")
                            == PackageManager.PERMISSION_GRANTED;
                } else {
                    NotificationManager nm = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
                    postNotifs = nm == null || nm.areNotificationsEnabled();
                }
            }
        } catch (Throwable ignored) {}

        try {
            root.put("type", "permissions");
            root.put("notification_listener", notifListener);
            root.put("post_notifications", postNotifs);
            root.put("companion_version", CompanionService.PROTOCOL_VERSION);
        } catch (Throwable ignored) {}
        return root.toString();
    }

    public static String buildNotificationsJson(Context context) {
        JSONObject root = new JSONObject();
        boolean enabled = false;
        JSONArray items = new JSONArray();
        try {
            enabled = CompanionNotificationListener.isNotificationAccessEnabled(context);
            List<CompanionNotificationListener.NotificationSnapshot> list =
                    CompanionNotificationListener.getActiveNotificationSnapshots(context);
            for (CompanionNotificationListener.NotificationSnapshot n : list) {
                JSONObject item = new JSONObject();
                item.put("key", n.key);
                item.put("package", n.packageName);
                item.put("app_name", n.appName);
                item.put("title", n.title);
                item.put("text", n.text);
                item.put("post_time", n.postTime);
                item.put("ongoing", n.isOngoing);
                item.put("clearable", n.isClearable);
                items.put(item);
            }
        } catch (Throwable ignored) {}

        try {
            root.put("type", "notifications");
            root.put("enabled", enabled);
            root.put("items", items);
        } catch (Throwable ignored) {}
        return root.toString();
    }

    public static String buildMediaJson(Context context) {
        JSONObject root = new JSONObject();
        CompanionNotificationListener.MediaSnapshot snap = CompanionNotificationListener.getMediaSnapshot(context);
        try {
            root.put("type", "media");
            root.put("active", snap.active);
            root.put("package", snap.packageName);
            root.put("app_name", snap.appName);
            root.put("title", snap.title);
            root.put("artist", snap.artist);
            root.put("album", snap.album);
            root.put("playing", snap.isPlaying);
            root.put("position_ms", snap.positionMs);
            root.put("duration_ms", snap.durationMs);
            root.put("artwork_b64", snap.artworkBase64);
        } catch (Throwable ignored) {}
        return root.toString();
    }

    private static JSONObject collectBattery(Context context) {
        JSONObject obj = new JSONObject();
        int percentage = 0;
        boolean charging = false;
        int plugged = 0;
        double temperature = 0.0;
        double voltage = 0.0;
        int currentMa = 0;
        boolean batterySaver = false;

        try {
            Intent intent = context.registerReceiver(null, new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
            if (intent != null) {
                int level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1);
                int scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100);
                if (level >= 0 && scale > 0) {
                    percentage = Math.max(0, Math.min(100, Math.round(level * 100f / scale)));
                }
                int status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1);
                plugged = intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0);
                charging = (status == BatteryManager.BATTERY_STATUS_CHARGING)
                        || (status == BatteryManager.BATTERY_STATUS_FULL && plugged != 0)
                        || (plugged != 0);

                int tempTenths = intent.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, 0);
                temperature = Math.round(tempTenths) / 10.0;

                int voltRaw = intent.getIntExtra(BatteryManager.EXTRA_VOLTAGE, 0);
                if (voltRaw > 100) {
                    voltage = Math.round(voltRaw / 10.0) / 100.0;
                } else if (voltRaw > 0) {
                    voltage = (double) voltRaw;
                }
            }
        } catch (Throwable ignored) {}

        try {
            BatteryManager bm = (BatteryManager) context.getSystemService(Context.BATTERY_SERVICE);
            if (bm != null) {
                if (percentage == 0) {
                    int cap = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY);
                    if (cap >= 0 && cap <= 100) {
                        percentage = cap;
                    }
                }
                int rawCurrent = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CURRENT_NOW);
                if (rawCurrent != Integer.MIN_VALUE) {
                    if (Math.abs(rawCurrent) > 10000) {
                        currentMa = rawCurrent / 1000;
                    } else {
                        currentMa = rawCurrent;
                    }
                }
            }
        } catch (Throwable ignored) {}

        try {
            PowerManager pm = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
            if (pm != null) {
                batterySaver = pm.isPowerSaveMode();
            }
        } catch (Throwable ignored) {}

        try {
            obj.put("percentage", percentage);
            obj.put("charging", charging);
            obj.put("plugged", plugged);
            obj.put("temperature", temperature);
            obj.put("voltage", voltage);
            obj.put("current_ma", currentMa);
            obj.put("battery_saver", batterySaver);
        } catch (Throwable ignored) {}
        return obj;
    }

    private static JSONObject collectStates(Context context) {
        JSONObject obj = new JSONObject();
        boolean wifi = false;
        String wifiName = "";
        boolean bluetooth = false;
        boolean airplane = false;
        boolean mute = false;
        boolean rotationLock = false;
        boolean screenOn = true;

        // Wi-Fi state & SSID
        try {
            Context appCtx = context.getApplicationContext();
            WifiManager wm = (WifiManager) (appCtx != null ? appCtx : context).getSystemService(Context.WIFI_SERVICE);
            if (wm != null) {
                wifi = wm.isWifiEnabled();
                if (wifi) {
                    try {
                        WifiInfo info = wm.getConnectionInfo();
                        if (info != null) {
                            String ssid = info.getSSID();
                            if (ssid != null) {
                                String cleaned = ssid.trim();
                                if (cleaned.startsWith("\"") && cleaned.endsWith("\"") && cleaned.length() >= 2) {
                                    cleaned = cleaned.substring(1, cleaned.length() - 1);
                                }
                                if (!cleaned.isEmpty()
                                        && !"<unknown ssid>".equalsIgnoreCase(cleaned)
                                        && !"0x".equalsIgnoreCase(cleaned)) {
                                    wifiName = cleaned;
                                }
                            }
                        }
                    } catch (Throwable ignored) {}
                }
            }
        } catch (Throwable ignored) {}

        // Bluetooth state (with Settings.Global fallback for strict OEM ROMs)
        try {
            BluetoothAdapter adapter = null;
            BluetoothManager btm = (BluetoothManager) context.getSystemService(Context.BLUETOOTH_SERVICE);
            if (btm != null) {
                adapter = btm.getAdapter();
            }
            if (adapter != null) {
                bluetooth = adapter.isEnabled();
            } else {
                bluetooth = Settings.Global.getInt(context.getContentResolver(), Settings.Global.BLUETOOTH_ON, 0) != 0;
            }
        } catch (Throwable t) {
            try {
                bluetooth = Settings.Global.getInt(context.getContentResolver(), Settings.Global.BLUETOOTH_ON, 0) != 0;
            } catch (Throwable ignored) {}
        }

        // Airplane mode
        try {
            airplane = Settings.Global.getInt(context.getContentResolver(), Settings.Global.AIRPLANE_MODE_ON, 0) != 0;
        } catch (Throwable ignored) {}

        // Mute / silent / vibrate state
        try {
            AudioManager am = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
            if (am != null) {
                int ringerMode = am.getRingerMode();
                mute = (ringerMode == AudioManager.RINGER_MODE_SILENT
                        || ringerMode == AudioManager.RINGER_MODE_VIBRATE);
            }
        } catch (Throwable ignored) {}

        // Rotation lock (ACCELEROMETER_ROTATION == 0 means locked)
        try {
            rotationLock = Settings.System.getInt(
                    context.getContentResolver(),
                    Settings.System.ACCELEROMETER_ROTATION,
                    1
            ) == 0;
        } catch (Throwable ignored) {}

        // Screen on / interactive
        try {
            PowerManager pm = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
            if (pm != null) {
                screenOn = pm.isInteractive();
            }
        } catch (Throwable ignored) {}

        try {
            obj.put("wifi", wifi);
            obj.put("wifi_name", wifiName);
            obj.put("bluetooth", bluetooth);
            obj.put("airplane", airplane);
            obj.put("mute", mute);
            obj.put("rotation_lock", rotationLock);
            obj.put("screen_on", screenOn);
        } catch (Throwable ignored) {}
        return obj;
    }

    private static JSONArray collectVolumes(Context context) {
        JSONArray arr = new JSONArray();
        AudioManager am = null;
        try {
            am = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
        } catch (Throwable ignored) {}

        for (int i = 0; i < VOLUME_STREAM_NAMES.length; i++) {
            int current = 0;
            int max = 0;
            if (am != null) {
                try {
                    current = am.getStreamVolume(VOLUME_STREAM_TYPES[i]);
                    max = am.getStreamMaxVolume(VOLUME_STREAM_TYPES[i]);
                } catch (Throwable ignored) {}
            }
            try {
                JSONObject item = new JSONObject();
                item.put("stream", VOLUME_STREAM_NAMES[i]);
                item.put("current", current);
                item.put("max", max);
                arr.put(item);
            } catch (Throwable ignored) {}
        }
        return arr;
    }

    private static int resolveStreamType(String streamName) {
        String norm = streamName.trim().toLowerCase(Locale.ROOT);
        for (int i = 0; i < VOLUME_STREAM_NAMES.length; i++) {
            if (VOLUME_STREAM_NAMES[i].equals(norm)) {
                return VOLUME_STREAM_TYPES[i];
            }
        }
        return Integer.MIN_VALUE;
    }
}
