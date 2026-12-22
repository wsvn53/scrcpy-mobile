package com.scrcpy.remote.companion;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.os.Build;
import android.os.IBinder;
import android.os.SystemClock;
import android.provider.Settings;

import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CopyOnWriteArraySet;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Lightweight Android Companion Service listening on `localabstract:scrcpy_companion`.
 *
 * Zero Wi-Fi port exposure, zero `adb reverse` needed: iPad connects directly over the
 * existing ADB transport (`localabstract:scrcpy_companion`) to query authentic home-screen
 * themed icons, cloned/multi-user apps, custom clone labels, real-time telemetry,
 * notifications, media controls, and volume controls.
 *
 * Modular design: copy these Java classes into `scrcpy-android-cam` later to merge!
 */
public final class CompanionService extends Service {

    public static final String SOCKET_NAME = "scrcpy_companion";
    public static final int PROTOCOL_VERSION = 3;
    private static final String CHANNEL_ID = "scrcpy_companion_channel";
    private static final int NOTIFICATION_ID = 41021;
    private static final long SUBSCRIBE_TICK_MS = 2500L;
    private static final long EVENT_COALESCE_MS = 40L;

    private final AtomicBoolean running = new AtomicBoolean(false);
    private final CopyOnWriteArraySet<Runnable> telemetryWakeups = new CopyOnWriteArraySet<>();
    private LocalServerSocket serverSocket;
    private Thread acceptThread;
    private ExecutorService clientPool;

    @Override
    public void onCreate() {
        super.onCreate();
        startForegroundSilent();
        startSocketServer();
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        startForegroundSilent();
        startSocketServer();
        return START_STICKY;
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public void onDestroy() {
        running.set(false);
        notifyTelemetrySubscribers();
        try {
            if (serverSocket != null) serverSocket.close();
        } catch (Throwable ignored) {}
        if (clientPool != null) clientPool.shutdownNow();
        super.onDestroy();
    }

    private void startForegroundSilent() {
        try {
            Notification.Builder builder;
            if (Build.VERSION.SDK_INT >= 26) {
                NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
                if (nm != null) {
                    NotificationChannel ch = new NotificationChannel(
                            CHANNEL_ID, "Scrcpy Companion", NotificationManager.IMPORTANCE_MIN
                    );
                    ch.setShowBadge(false);
                    nm.createNotificationChannel(ch);
                }
                builder = new Notification.Builder(this, CHANNEL_ID);
            } else {
                builder = new Notification.Builder(this);
            }
            Notification notif = builder
                    .setContentTitle("Scrcpy Companion")
                    .setContentText("Ready for multi-window app launcher")
                    .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
                    .setOngoing(true)
                    .build();

            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(NOTIFICATION_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC);
            } else {
                startForeground(NOTIFICATION_ID, notif);
            }
        } catch (Throwable ignored) {}
    }

    private synchronized void startSocketServer() {
        if (running.get() && serverSocket != null) return;
        try {
            serverSocket = new LocalServerSocket(SOCKET_NAME);
            running.set(true);
            clientPool = Executors.newCachedThreadPool();
            acceptThread = new Thread(this::acceptLoop, "scrcpy-companion-accept");
            acceptThread.start();
        } catch (Throwable ignored) {}
    }

    private void acceptLoop() {
        while (running.get()) {
            try {
                LocalSocket client = serverSocket.accept();
                if (client != null && clientPool != null) {
                    clientPool.execute(() -> handleClient(client));
                }
            } catch (Throwable t) {
                if (!running.get()) break;
                try { Thread.sleep(100); } catch (InterruptedException ignored) {}
            }
        }
    }

    private void handleClient(LocalSocket socket) {
        try (LocalSocket s = socket;
             BufferedReader reader = new BufferedReader(new InputStreamReader(s.getInputStream(), StandardCharsets.UTF_8));
             BufferedWriter writer = new BufferedWriter(new OutputStreamWriter(s.getOutputStream(), StandardCharsets.UTF_8))) {

            String requestLine = reader.readLine();
            if (requestLine == null) return;
            String trimmed = requestLine.trim();
            if (trimmed.isEmpty()) return;

            String[] tokens = trimmed.split("\\s+");
            String cmd = tokens[0].toUpperCase(java.util.Locale.ROOT);
            Map<String, String> opts = parseOpts(tokens, 1);

            Set<String> extraClones = parseExtraClones(opts.get("extra_clones"));

            if ("PING".equals(cmd)) {
                writer.write("PONG\t" + PROTOCOL_VERSION + "\t"
                        + CompanionAppScanner.sanitizeSingleLine(Build.BRAND) + "\t"
                        + Build.VERSION.SDK_INT + "\n");
                writer.flush();
            } else if ("LIST".equals(cmd)) {
                CompanionAppScanner.ScanSnapshot snap = CompanionAppScanner.scanAll(this, extraClones);
                writeListResponse(writer, snap);
            } else if ("ICONS".equals(cmd)) {
                CompanionAppScanner.ScanSnapshot snap = CompanionAppScanner.scanAll(this, extraClones);
                writeIconsResponse(writer, snap, opts);
            } else if ("SUBSCRIBE".equals(cmd)) {
                handleSubscribe(reader, writer);
            } else if ("CMD".equals(cmd)) {
                String jsonPayload = "";
                int firstSpace = trimmed.indexOf(' ');
                if (firstSpace > 0 && firstSpace + 1 < trimmed.length()) {
                    jsonPayload = trimmed.substring(firstSpace + 1).trim();
                }
                handleCmd(writer, jsonPayload);
            } else if ("STOP".equals(cmd)) {
                writer.write("BYE\n");
                writer.flush();
                stopSelf();
            } else {
                writer.write("HELPER_ERR\tUnknown command: " + cmd + "\n");
                writer.flush();
            }
        } catch (Throwable ignored) {}
    }

    private void handleSubscribe(BufferedReader reader, BufferedWriter writer) throws Exception {
        final AtomicBoolean alive = new AtomicBoolean(true);
        final AtomicBoolean notifOrMediaDirty = new AtomicBoolean(false);
        final AtomicBoolean telemetryDirty = new AtomicBoolean(false);
        final Object signalLock = new Object();

        Runnable onNotifOrMediaChanged = () -> {
            notifOrMediaDirty.set(true);
            synchronized (signalLock) {
                signalLock.notifyAll();
            }
        };
        Runnable onTelemetryChanged = () -> {
            telemetryDirty.set(true);
            synchronized (signalLock) {
                signalLock.notifyAll();
            }
        };

        // Watch client socket EOF in background so disconnect wakes the push loop immediately
        ExecutorService pool = clientPool;
        if (pool != null && !pool.isShutdown()) {
            try {
                pool.execute(() -> {
                    try {
                        while (running.get() && alive.get()) {
                            int ch = reader.read();
                            if (ch == -1) break;
                        }
                    } catch (Throwable ignored) {
                    } finally {
                        alive.set(false);
                        synchronized (signalLock) {
                            signalLock.notifyAll();
                        }
                    }
                });
            } catch (Throwable ignored) {}
        }

        CompanionNotificationListener.addChangeListener(onNotifOrMediaChanged);
        telemetryWakeups.add(onTelemetryChanged);
        try {
            // Initial full snapshot: permissions, telemetry, notifications, media
            writeJsonLine(writer, CompanionTelemetryCollector.buildPermissionsJson(this));
            writeJsonLine(writer, CompanionTelemetryCollector.buildTelemetryJson(this));
            writeJsonLine(writer, CompanionTelemetryCollector.buildNotificationsJson(this));
            writeJsonLine(writer, CompanionTelemetryCollector.buildMediaJson(this));

            long lastPeriodicMs = SystemClock.elapsedRealtime();

            while (running.get() && alive.get()) {
                long now = SystemClock.elapsedRealtime();
                long waitMs = SUBSCRIBE_TICK_MS - (now - lastPeriodicMs);

                if (!notifOrMediaDirty.get() && !telemetryDirty.get() && waitMs > 0L) {
                    synchronized (signalLock) {
                        if (running.get() && alive.get() && !notifOrMediaDirty.get() && !telemetryDirty.get()) {
                            try {
                                signalLock.wait(waitMs);
                            } catch (InterruptedException ignored) {
                                break;
                            }
                        }
                    }
                }

                if (!running.get() || !alive.get()) {
                    break;
                }

                boolean pushedMediaThisCycle = false;
                boolean pushedTelemetryThisCycle = false;

                if (notifOrMediaDirty.getAndSet(false)) {
                    // Brief coalescing window for bursty notification/media callbacks
                    try {
                        Thread.sleep(EVENT_COALESCE_MS);
                    } catch (InterruptedException ignored) {
                        break;
                    }
                    notifOrMediaDirty.set(false);
                    if (!running.get() || !alive.get()) break;

                    writeJsonLine(writer, CompanionTelemetryCollector.buildNotificationsJson(this));
                    writeJsonLine(writer, CompanionTelemetryCollector.buildMediaJson(this));
                    pushedMediaThisCycle = true;
                }

                if (telemetryDirty.getAndSet(false)) {
                    if (!running.get() || !alive.get()) break;
                    writeJsonLine(writer, CompanionTelemetryCollector.buildTelemetryJson(this));
                    pushedTelemetryThisCycle = true;
                }

                now = SystemClock.elapsedRealtime();
                if (now - lastPeriodicMs >= SUBSCRIBE_TICK_MS) {
                    lastPeriodicMs = now;
                    if (!pushedTelemetryThisCycle) {
                        writeJsonLine(writer, CompanionTelemetryCollector.buildTelemetryJson(this));
                    }
                    if (!pushedMediaThisCycle) {
                        writeJsonLine(writer, CompanionTelemetryCollector.buildMediaJson(this));
                    }
                    writeJsonLine(writer, CompanionTelemetryCollector.buildPermissionsJson(this));
                }
            }
        } finally {
            alive.set(false);
            CompanionNotificationListener.removeChangeListener(onNotifOrMediaChanged);
            telemetryWakeups.remove(onTelemetryChanged);
        }
    }

    private void handleCmd(BufferedWriter writer, String jsonPayload) throws Exception {
        if (jsonPayload == null || jsonPayload.isEmpty()) {
            writeCmdError(writer, "Empty CMD JSON payload");
            return;
        }
        try {
            JSONObject req = new JSONObject(jsonPayload);
            String action = req.optString("action", "").trim();
            if (action.isEmpty()) {
                writeCmdError(writer, "Missing action");
                return;
            }

            if ("media_play_pause".equals(action)) {
                boolean ok = CompanionNotificationListener.dispatchMediaAction(this, "play_pause");
                if (ok) {
                    writeCmdOk(writer, action);
                } else {
                    writeCmdError(writer, "Failed to dispatch media_play_pause");
                }
            } else if ("media_play".equals(action)) {
                boolean ok = CompanionNotificationListener.dispatchMediaAction(this, "play");
                if (ok) {
                    writeCmdOk(writer, action);
                } else {
                    writeCmdError(writer, "Failed to dispatch media_play");
                }
            } else if ("media_pause".equals(action)) {
                boolean ok = CompanionNotificationListener.dispatchMediaAction(this, "pause");
                if (ok) {
                    writeCmdOk(writer, action);
                } else {
                    writeCmdError(writer, "Failed to dispatch media_pause");
                }
            } else if ("media_next".equals(action)) {
                boolean ok = CompanionNotificationListener.dispatchMediaAction(this, "next");
                if (ok) {
                    writeCmdOk(writer, action);
                } else {
                    writeCmdError(writer, "Failed to dispatch media_next");
                }
            } else if ("media_prev".equals(action)) {
                boolean ok = CompanionNotificationListener.dispatchMediaAction(this, "previous");
                if (ok) {
                    writeCmdOk(writer, action);
                } else {
                    writeCmdError(writer, "Failed to dispatch media_prev");
                }
            } else if ("set_volume".equals(action)) {
                String stream = req.optString("stream", "").trim();
                if (stream.isEmpty() || !req.has("value")) {
                    writeCmdError(writer, "Missing stream or value");
                    return;
                }
                int value = req.getInt("value");
                boolean ok = CompanionTelemetryCollector.setStreamVolume(this, stream, value);
                if (ok) {
                    notifyTelemetrySubscribers();
                    writeCmdOk(writer, action);
                } else {
                    writeCmdError(writer, "Failed to set volume for stream: " + stream);
                }
            } else if ("dismiss_notification".equals(action)) {
                String key = req.optString("key", "");
                if (key.isEmpty()) {
                    writeCmdError(writer, "Missing notification key");
                    return;
                }
                boolean ok = CompanionNotificationListener.dismissNotification(key);
                if (ok) {
                    writeCmdOk(writer, action);
                } else {
                    writeCmdError(writer, "Notification listener not active or dismiss failed");
                }
            } else if ("clear_all_notifications".equals(action)) {
                boolean ok = CompanionNotificationListener.dismissAllNotifications();
                if (ok) {
                    writeCmdOk(writer, action);
                } else {
                    writeCmdError(writer, "Notification listener not active or clear_all failed");
                }
            } else if ("open_notification_settings".equals(action)) {
                try {
                    Intent intent = new Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS);
                    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                    startActivity(intent);
                    writeCmdOk(writer, action);
                } catch (Throwable t) {
                    writeCmdError(writer, "Failed to open notification settings: " + t.getMessage());
                }
            } else {
                writeCmdError(writer, "Unknown action: " + action);
            }
        } catch (Throwable t) {
            writeCmdError(writer, "Invalid CMD JSON: " + t.getMessage());
        }
    }

    private void notifyTelemetrySubscribers() {
        for (Runnable r : telemetryWakeups) {
            try {
                r.run();
            } catch (Throwable ignored) {}
        }
    }

    private static void writeJsonLine(BufferedWriter writer, String json) throws Exception {
        writer.write(json);
        writer.write('\n');
        writer.flush();
    }

    private static void writeCmdOk(BufferedWriter writer, String action) throws Exception {
        JSONObject resp = new JSONObject();
        resp.put("ok", true);
        resp.put("action", action);
        writeJsonLine(writer, resp.toString());
    }

    private static void writeCmdError(BufferedWriter writer, String error) throws Exception {
        JSONObject resp = new JSONObject();
        resp.put("ok", false);
        resp.put("error", error != null ? error : "Unknown error");
        writeJsonLine(writer, resp.toString());
    }

    private void writeListResponse(BufferedWriter writer, CompanionAppScanner.ScanSnapshot snap) throws Exception {
        writer.write("HELPER_OK\t3\n");
        for (CompanionAppScanner.UserRecord u : snap.users) {
            writer.write("USER\t" + u.userId + "\t" + CompanionAppScanner.sanitizeSingleLine(u.name) + "\n");
        }
        for (CompanionAppScanner.IconPackMeta pack : snap.iconPacks) {
            writer.write("PACK\t" + pack.packageName + "\t"
                    + CompanionAppScanner.b64(pack.displayName) + "\t"
                    + (pack.isActive ? "1" : "0") + "\n");
        }
        for (CompanionAppScanner.AppRecord app : snap.apps) {
            writer.write("APP\t"
                    + app.userId + "\t"
                    + app.packageName + "\t"
                    + (app.isSystem ? "1" : "0") + "\t"
                    + CompanionAppScanner.sanitizeSingleLine(app.activityName) + "\t"
                    + CompanionAppScanner.b64(app.label) + "\t"
                    + CompanionAppScanner.b64(app.customAlias) + "\n");
        }
        writer.write("HELPER_END\n");
        writer.flush();
    }

    private void writeIconsResponse(
            BufferedWriter writer,
            CompanionAppScanner.ScanSnapshot snap,
            Map<String, String> opts
    ) throws Exception {
        String mode = opts.getOrDefault("mode", "auto");
        int iconSize = 112;
        try {
            if (opts.containsKey("size")) {
                iconSize = Math.max(48, Math.min(192, Integer.parseInt(opts.get("size"))));
            }
        } catch (Throwable ignored) {}

        // Always stream ALL launchable apps in priority order:
        // cloned apps -> third-party apps -> system apps, so toggling "Show System Apps"
        // never reveals missing icons while visible third-party/cloned apps still appear first!
        java.util.List<CompanionAppScanner.AppRecord> prioritized = new java.util.ArrayList<>(snap.apps);
        java.util.Collections.sort(prioritized, (a, b) -> {
            int rankA = (a.userId != 0) ? 0 : (!a.isSystem ? 1 : 2);
            int rankB = (b.userId != 0) ? 0 : (!b.isSystem ? 1 : 2);
            if (rankA != rankB) return Integer.compare(rankA, rankB);
            return a.label.compareToIgnoreCase(b.label);
        });

        final int targetIconSize = iconSize;
        CompanionIconEngine.RenderContext rc = CompanionIconEngine.prepare(this, snap, mode, targetIconSize);
        ExecutorService renderPool = Executors.newFixedThreadPool(4);
        final Object writeLock = new Object();
        try {
            String activePkg = rc.activePack != null ? rc.activePack.packageName : "";
            String activeLabel = rc.activePack != null ? rc.activePack.displayName : "";
            writer.write("HELPER_ICONS_BEGIN\t" + activePkg + "\t" + CompanionAppScanner.b64(activeLabel) + "\n");
            writer.flush();

            java.util.List<java.util.concurrent.Future<?>> futures = new java.util.ArrayList<>(prioritized.size());
            for (final CompanionAppScanner.AppRecord app : prioritized) {
                futures.add(renderPool.submit(() -> {
                    try {
                        String b64Png = CompanionIconEngine.renderIconBase64Png(this, snap, rc, app, targetIconSize);
                        if (b64Png != null && !b64Png.isEmpty()) {
                            synchronized (writeLock) {
                                writer.write("ICON\t" + app.userId + "\t" + app.packageName + "\t" + b64Png + "\n");
                                writer.flush();
                            }
                        }
                    } catch (Throwable ignored) {}
                }));
            }
            for (java.util.concurrent.Future<?> f : futures) {
                try { f.get(); } catch (Throwable ignored) {}
            }
            synchronized (writeLock) {
                writer.write("HELPER_ICONS_END\n");
                writer.flush();
            }
        } finally {
            renderPool.shutdownNow();
            rc.recycle();
        }
    }

    private static Map<String, String> parseOpts(String[] tokens, int start) {
        Map<String, String> map = new HashMap<>();
        for (int i = start; i < tokens.length; i++) {
            int eq = tokens[i].indexOf('=');
            if (eq > 0) {
                map.put(tokens[i].substring(0, eq), tokens[i].substring(eq + 1));
            }
        }
        return map;
    }

    private static Set<String> parseExtraClones(String raw) {
        Set<String> set = new HashSet<>();
        if (raw == null || raw.isEmpty()) return set;
        for (String item : Arrays.asList(raw.split(","))) {
            String clean = item.trim();
            if (CompanionAppScanner.isValidPkg(clean)) set.add(clean);
        }
        return set;
    }
}
