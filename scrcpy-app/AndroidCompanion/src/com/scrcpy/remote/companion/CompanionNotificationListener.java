package com.scrcpy.remote.companion;

import android.app.Notification;
import android.content.ComponentName;
import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.media.AudioManager;
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.util.Base64;
import android.view.KeyEvent;

import java.io.ByteArrayOutputStream;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CopyOnWriteArraySet;

/**
 * Modular NotificationListenerService + MediaSession monitor for Scrcpy Companion.
 * Designed to be copied directly into `scrcpy-android-cam` with zero external dependencies.
 */
public final class CompanionNotificationListener extends NotificationListenerService {

    private static final String OWN_PACKAGE = "com.scrcpy.remote.companion";
    private static final int MAX_NOTIFICATIONS = 30;
    private static final int MAX_TITLE_LEN = 200;
    private static final int MAX_TEXT_LEN = 600;
    private static final int MAX_ARTWORK_DIM = 96;
    private static final int MAX_ARTWORK_B64_BYTES = 24 * 1024;

    private static volatile CompanionNotificationListener instance;
    private static final CopyOnWriteArraySet<Runnable> CHANGE_LISTENERS = new CopyOnWriteArraySet<>();

    // Artwork encoding cache to avoid re-encoding unchanged album covers every 2.5s tick
    private static final Object ARTWORK_CACHE_LOCK = new Object();
    private static String lastArtworkCacheKey = "";
    private static String lastArtworkCacheB64 = "";

    private final Object mediaWatchLock = new Object();
    private final Map<MediaController, MediaController.Callback> trackedControllers = new HashMap<>();
    private MediaSessionManager.OnActiveSessionsChangedListener sessionsChangedListener;
    private Handler mainHandler;

    public static final class NotificationSnapshot {
        public final String key;
        public final String packageName;
        public final String appName;
        public final String title;
        public final String text;
        public final long postTime;
        public final boolean isOngoing;
        public final boolean isClearable;

        public NotificationSnapshot(
                String key,
                String packageName,
                String appName,
                String title,
                String text,
                long postTime,
                boolean isOngoing,
                boolean isClearable
        ) {
            this.key = key != null ? key : "";
            this.packageName = packageName != null ? packageName : "";
            this.appName = appName != null ? appName : "";
            this.title = title != null ? title : "";
            this.text = text != null ? text : "";
            this.postTime = postTime;
            this.isOngoing = isOngoing;
            this.isClearable = isClearable;
        }
    }

    public static final class MediaSnapshot {
        public final boolean active;
        public final String packageName;
        public final String appName;
        public final String title;
        public final String artist;
        public final String album;
        public final boolean isPlaying;
        public final long positionMs;
        public final long durationMs;
        public final String artworkBase64;

        public MediaSnapshot(
                boolean active,
                String packageName,
                String appName,
                String title,
                String artist,
                String album,
                boolean isPlaying,
                long positionMs,
                long durationMs,
                String artworkBase64
        ) {
            this.active = active;
            this.packageName = packageName != null ? packageName : "";
            this.appName = appName != null ? appName : "";
            this.title = title != null ? title : "";
            this.artist = artist != null ? artist : "";
            this.album = album != null ? album : "";
            this.isPlaying = isPlaying;
            this.positionMs = Math.max(0L, positionMs);
            this.durationMs = Math.max(0L, durationMs);
            this.artworkBase64 = artworkBase64 != null ? artworkBase64 : "";
        }

        public static MediaSnapshot inactive() {
            return new MediaSnapshot(false, "", "", "", "", "", false, 0L, 0L, "");
        }
    }

    public static void addChangeListener(Runnable listener) {
        if (listener != null) {
            CHANGE_LISTENERS.add(listener);
        }
    }

    public static void removeChangeListener(Runnable listener) {
        if (listener != null) {
            CHANGE_LISTENERS.remove(listener);
        }
    }

    public static void notifyChangeListeners() {
        for (Runnable r : CHANGE_LISTENERS) {
            try {
                r.run();
            } catch (Throwable ignored) {}
        }
    }

    public static boolean isNotificationAccessEnabled(Context context) {
        if (context == null) return false;
        try {
            String flat = Settings.Secure.getString(
                    context.getContentResolver(),
                    "enabled_notification_listeners"
            );
            if (flat == null || flat.isEmpty()) return false;
            String pkg = context.getPackageName();
            if (pkg == null || pkg.isEmpty()) pkg = OWN_PACKAGE;
            return flat.contains(pkg) || flat.contains(OWN_PACKAGE);
        } catch (Throwable ignored) {
            return false;
        }
    }

    @Override
    public void onCreate() {
        super.onCreate();
        mainHandler = new Handler(Looper.getMainLooper());
    }

    @Override
    public void onListenerConnected() {
        super.onListenerConnected();
        instance = this;
        registerMediaSessionWatcher();
        notifyChangeListeners();
    }

    @Override
    public void onListenerDisconnected() {
        unregisterMediaSessionWatcher();
        if (instance == this) {
            instance = null;
        }
        notifyChangeListeners();
        super.onListenerDisconnected();
    }

    @Override
    public void onDestroy() {
        unregisterMediaSessionWatcher();
        if (instance == this) {
            instance = null;
        }
        super.onDestroy();
    }

    @Override
    public void onNotificationPosted(StatusBarNotification sbn) {
        if (sbn != null && OWN_PACKAGE.equals(sbn.getPackageName())) {
            return;
        }
        notifyChangeListeners();
    }

    @Override
    public void onNotificationRemoved(StatusBarNotification sbn) {
        if (sbn != null && OWN_PACKAGE.equals(sbn.getPackageName())) {
            return;
        }
        notifyChangeListeners();
    }

    private void registerMediaSessionWatcher() {
        synchronized (mediaWatchLock) {
            try {
                MediaSessionManager msm = (MediaSessionManager) getSystemService(Context.MEDIA_SESSION_SERVICE);
                if (msm == null) return;
                ComponentName cn = new ComponentName(this, CompanionNotificationListener.class);
                if (sessionsChangedListener != null) {
                    try {
                        msm.removeOnActiveSessionsChangedListener(sessionsChangedListener);
                    } catch (Throwable ignored) {}
                }
                sessionsChangedListener = controllers -> {
                    syncTrackedControllers(controllers);
                    notifyChangeListeners();
                };
                if (mainHandler == null) {
                    mainHandler = new Handler(Looper.getMainLooper());
                }
                msm.addOnActiveSessionsChangedListener(sessionsChangedListener, cn, mainHandler);
                syncTrackedControllers(msm.getActiveSessions(cn));
            } catch (Throwable ignored) {}
        }
    }

    private void unregisterMediaSessionWatcher() {
        synchronized (mediaWatchLock) {
            try {
                if (sessionsChangedListener != null) {
                    MediaSessionManager msm = (MediaSessionManager) getSystemService(Context.MEDIA_SESSION_SERVICE);
                    if (msm != null) {
                        msm.removeOnActiveSessionsChangedListener(sessionsChangedListener);
                    }
                    sessionsChangedListener = null;
                }
            } catch (Throwable ignored) {}
            clearTrackedControllersLocked();
        }
    }

    private void syncTrackedControllers(List<MediaController> controllers) {
        synchronized (mediaWatchLock) {
            clearTrackedControllersLocked();
            if (controllers == null) return;
            for (MediaController controller : controllers) {
                if (controller == null) continue;
                MediaController.Callback cb = new MediaController.Callback() {
                    @Override
                    public void onPlaybackStateChanged(PlaybackState state) {
                        notifyChangeListeners();
                    }

                    @Override
                    public void onMetadataChanged(MediaMetadata metadata) {
                        notifyChangeListeners();
                    }

                    @Override
                    public void onSessionDestroyed() {
                        notifyChangeListeners();
                    }
                };
                try {
                    controller.registerCallback(cb, mainHandler);
                    trackedControllers.put(controller, cb);
                } catch (Throwable ignored) {}
            }
        }
    }

    private void clearTrackedControllersLocked() {
        for (Map.Entry<MediaController, MediaController.Callback> entry : trackedControllers.entrySet()) {
            try {
                entry.getKey().unregisterCallback(entry.getValue());
            } catch (Throwable ignored) {}
        }
        trackedControllers.clear();
    }

    public static List<NotificationSnapshot> getActiveNotificationSnapshots(Context context) {
        CompanionNotificationListener svc = instance;
        if (svc == null) return Collections.emptyList();

        StatusBarNotification[] sbns;
        try {
            sbns = svc.getActiveNotifications();
        } catch (Throwable ignored) {
            return Collections.emptyList();
        }
        if (sbns == null || sbns.length == 0) {
            return Collections.emptyList();
        }

        // First pass: record groups that have concrete child notifications so we can hide
        // redundant group summary placeholders.
        Set<String> groupsWithChildren = new HashSet<>();
        for (StatusBarNotification sbn : sbns) {
            if (sbn == null) continue;
            Notification n = sbn.getNotification();
            if (n == null) continue;
            String pkg = sbn.getPackageName();
            if (pkg == null || OWN_PACKAGE.equals(pkg)) continue;
            boolean isGroupSummary = (n.flags & Notification.FLAG_GROUP_SUMMARY) != 0;
            String groupKey = sbn.getGroupKey();
            if (!isGroupSummary && groupKey != null && !groupKey.isEmpty()) {
                groupsWithChildren.add(pkg + "|" + groupKey);
            }
        }

        Context appCtx = context != null ? context : svc;
        Map<String, String> appNameCache = new HashMap<>();
        List<NotificationSnapshot> results = new ArrayList<>();

        for (StatusBarNotification sbn : sbns) {
            if (sbn == null) continue;
            try {
                String pkg = sbn.getPackageName();
                if (pkg == null || pkg.isEmpty() || OWN_PACKAGE.equals(pkg)) {
                    continue;
                }
                Notification notif = sbn.getNotification();
                if (notif == null) continue;

                Bundle extras = notif.extras;
                String title = extractNotificationTitle(extras);
                String text = extractNotificationText(extras, notif);

                boolean isGroupSummary = (notif.flags & Notification.FLAG_GROUP_SUMMARY) != 0;
                if (isGroupSummary) {
                    String gk = sbn.getGroupKey();
                    boolean hasChildren = gk != null && groupsWithChildren.contains(pkg + "|" + gk);
                    if (hasChildren || (title.isEmpty() && text.isEmpty())) {
                        continue;
                    }
                }

                if (title.isEmpty() && text.isEmpty()) {
                    continue;
                }

                String key = sbn.getKey();
                if (key == null || key.isEmpty()) continue;

                String appName = resolveAppName(appCtx, pkg, appNameCache);
                results.add(new NotificationSnapshot(
                        key,
                        pkg,
                        appName,
                        title,
                        text,
                        sbn.getPostTime(),
                        sbn.isOngoing(),
                        sbn.isClearable()
                ));
            } catch (Throwable ignored) {}
        }

        Collections.sort(results, (a, b) -> Long.compare(b.postTime, a.postTime));
        if (results.size() > MAX_NOTIFICATIONS) {
            return new ArrayList<>(results.subList(0, MAX_NOTIFICATIONS));
        }
        return results;
    }

    public static boolean dismissNotification(String key) {
        if (key == null || key.isEmpty()) return false;
        CompanionNotificationListener svc = instance;
        if (svc == null) return false;
        try {
            svc.cancelNotification(key);
            return true;
        } catch (Throwable ignored) {
            return false;
        }
    }

    public static boolean dismissAllNotifications() {
        CompanionNotificationListener svc = instance;
        if (svc == null) return false;
        try {
            svc.cancelAllNotifications();
            return true;
        } catch (Throwable ignored) {
            return false;
        }
    }

    public static MediaSnapshot getMediaSnapshot(Context context) {
        if (context == null) return MediaSnapshot.inactive();
        try {
            MediaController controller = findTopMediaController(context);
            if (controller == null) {
                return MediaSnapshot.inactive();
            }

            String pkg = controller.getPackageName();
            if (pkg == null) pkg = "";
            String appName = resolveAppName(context, pkg, null);

            MediaMetadata meta = controller.getMetadata();
            PlaybackState state = controller.getPlaybackState();

            String title = "";
            String artist = "";
            String album = "";
            long durationMs = 0L;
            Bitmap artwork = null;

            if (meta != null) {
                title = firstNonEmpty(
                        meta.getString(MediaMetadata.METADATA_KEY_DISPLAY_TITLE),
                        meta.getString(MediaMetadata.METADATA_KEY_TITLE)
                );
                artist = firstNonEmpty(
                        meta.getString(MediaMetadata.METADATA_KEY_ARTIST),
                        meta.getString(MediaMetadata.METADATA_KEY_ALBUM_ARTIST),
                        meta.getString(MediaMetadata.METADATA_KEY_DISPLAY_SUBTITLE)
                );
                album = firstNonEmpty(meta.getString(MediaMetadata.METADATA_KEY_ALBUM));
                long dur = meta.getLong(MediaMetadata.METADATA_KEY_DURATION);
                if (dur > 0L) durationMs = dur;

                artwork = meta.getBitmap(MediaMetadata.METADATA_KEY_ART);
                if (artwork == null) {
                    artwork = meta.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART);
                }
                if (artwork == null) {
                    artwork = meta.getBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON);
                }
            }

            boolean isPlaying = false;
            long positionMs = 0L;
            if (state != null) {
                int st = state.getState();
                isPlaying = (st == PlaybackState.STATE_PLAYING || st == PlaybackState.STATE_BUFFERING);
                long rawPos = state.getPosition();
                if (rawPos >= 0L) {
                    positionMs = rawPos;
                    if (st == PlaybackState.STATE_PLAYING) {
                        long lastUpdate = state.getLastPositionUpdateTime();
                        float speed = state.getPlaybackSpeed();
                        if (lastUpdate > 0L && speed > 0f) {
                            long delta = SystemClock.elapsedRealtime() - lastUpdate;
                            if (delta > 0L) {
                                positionMs += (long) (delta * speed);
                            }
                        }
                    }
                    if (durationMs > 0L && positionMs > durationMs) {
                        positionMs = durationMs;
                    }
                }
            }

            if (!isPlaying && title.isEmpty() && artist.isEmpty() && album.isEmpty()) {
                return MediaSnapshot.inactive();
            }

            String artworkB64 = encodeArtworkCached(pkg, title, album, artwork);
            return new MediaSnapshot(
                    true,
                    pkg,
                    appName,
                    truncate(title, MAX_TITLE_LEN),
                    truncate(artist, MAX_TITLE_LEN),
                    truncate(album, MAX_TITLE_LEN),
                    isPlaying,
                    positionMs,
                    durationMs,
                    artworkB64
            );
        } catch (Throwable ignored) {
            return MediaSnapshot.inactive();
        }
    }

    public static boolean dispatchMediaAction(Context context, String action) {
        if (context == null || action == null) return false;
        String norm = action.trim().toLowerCase(Locale.ROOT);
        if ("prev".equals(norm)) norm = "previous";

        // 1. Prefer active MediaController transport controls
        try {
            MediaController controller = findTopMediaController(context);
            if (controller != null) {
                MediaController.TransportControls tc = controller.getTransportControls();
                if (tc != null) {
                    if ("play_pause".equals(norm)) {
                        PlaybackState st = controller.getPlaybackState();
                        boolean playing = st != null && (
                                st.getState() == PlaybackState.STATE_PLAYING
                                        || st.getState() == PlaybackState.STATE_BUFFERING
                        );
                        if (playing) {
                            tc.pause();
                        } else {
                            tc.play();
                        }
                        return true;
                    } else if ("play".equals(norm)) {
                        tc.play();
                        return true;
                    } else if ("pause".equals(norm)) {
                        tc.pause();
                        return true;
                    } else if ("next".equals(norm)) {
                        tc.skipToNext();
                        return true;
                    } else if ("previous".equals(norm)) {
                        tc.skipToPrevious();
                        return true;
                    }
                }
            }
        } catch (Throwable ignored) {}

        // 2. Fallback to AudioManager media key events when no active MediaController exists
        int keyCode;
        if ("play_pause".equals(norm)) {
            keyCode = KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE;
        } else if ("play".equals(norm)) {
            keyCode = KeyEvent.KEYCODE_MEDIA_PLAY;
        } else if ("pause".equals(norm)) {
            keyCode = KeyEvent.KEYCODE_MEDIA_PAUSE;
        } else if ("next".equals(norm)) {
            keyCode = KeyEvent.KEYCODE_MEDIA_NEXT;
        } else if ("previous".equals(norm)) {
            keyCode = KeyEvent.KEYCODE_MEDIA_PREVIOUS;
        } else {
            return false;
        }

        try {
            AudioManager am = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
            if (am == null) return false;
            long eventTime = SystemClock.uptimeMillis();
            am.dispatchMediaKeyEvent(new KeyEvent(eventTime, eventTime, KeyEvent.ACTION_DOWN, keyCode, 0));
            am.dispatchMediaKeyEvent(new KeyEvent(eventTime, eventTime, KeyEvent.ACTION_UP, keyCode, 0));
            return true;
        } catch (Throwable ignored) {
            return false;
        }
    }

    private static MediaController findTopMediaController(Context context) {
        try {
            MediaSessionManager msm = (MediaSessionManager) context.getSystemService(Context.MEDIA_SESSION_SERVICE);
            if (msm == null) return null;
            ComponentName cn = new ComponentName(context, CompanionNotificationListener.class);
            List<MediaController> controllers = msm.getActiveSessions(cn);
            if (controllers == null || controllers.isEmpty()) return null;

            MediaController bestWithMeta = null;
            MediaController firstAny = null;

            for (MediaController c : controllers) {
                if (c == null) continue;
                if (firstAny == null) firstAny = c;

                PlaybackState st = c.getPlaybackState();
                int stateCode = st != null ? st.getState() : PlaybackState.STATE_NONE;
                if (stateCode == PlaybackState.STATE_PLAYING || stateCode == PlaybackState.STATE_BUFFERING) {
                    return c;
                }
                if (bestWithMeta == null && c.getMetadata() != null) {
                    String title = firstNonEmpty(
                            c.getMetadata().getString(MediaMetadata.METADATA_KEY_DISPLAY_TITLE),
                            c.getMetadata().getString(MediaMetadata.METADATA_KEY_TITLE)
                    );
                    if (!title.isEmpty()) {
                        bestWithMeta = c;
                    }
                }
            }
            return bestWithMeta != null ? bestWithMeta : firstAny;
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static String encodeArtworkCached(String pkg, String title, String album, Bitmap bitmap) {
        if (bitmap == null || bitmap.isRecycled()) return "";
        int w = bitmap.getWidth();
        int h = bitmap.getHeight();
        if (w <= 0 || h <= 0) return "";

        String cacheKey = pkg + "|" + title + "|" + album + "|" + w + "x" + h + "|" + bitmap.getGenerationId();
        synchronized (ARTWORK_CACHE_LOCK) {
            if (cacheKey.equals(lastArtworkCacheKey)) {
                return lastArtworkCacheB64;
            }
        }

        String encoded = encodeArtworkBase64(bitmap);
        synchronized (ARTWORK_CACHE_LOCK) {
            lastArtworkCacheKey = cacheKey;
            lastArtworkCacheB64 = encoded;
        }
        return encoded;
    }

    private static String encodeArtworkBase64(Bitmap src) {
        Bitmap scaled = null;
        try {
            int w = src.getWidth();
            int h = src.getHeight();
            if (w <= 0 || h <= 0) return "";

            int dstW = w;
            int dstH = h;
            if (w > MAX_ARTWORK_DIM || h > MAX_ARTWORK_DIM) {
                float scale = Math.min((float) MAX_ARTWORK_DIM / w, (float) MAX_ARTWORK_DIM / h);
                dstW = Math.max(1, Math.round(w * scale));
                dstH = Math.max(1, Math.round(h * scale));
                scaled = Bitmap.createScaledBitmap(src, dstW, dstH, true);
            }
            Bitmap target = scaled != null ? scaled : src;

            int[] qualities = new int[]{80, 65, 50, 35};
            for (int q : qualities) {
                ByteArrayOutputStream baos = new ByteArrayOutputStream();
                if (!target.compress(Bitmap.CompressFormat.JPEG, q, baos)) {
                    continue;
                }
                byte[] bytes = baos.toByteArray();
                String b64 = Base64.encodeToString(bytes, Base64.NO_WRAP);
                if (b64.length() <= MAX_ARTWORK_B64_BYTES) {
                    return b64;
                }
            }
            return "";
        } catch (Throwable ignored) {
            return "";
        } finally {
            if (scaled != null && scaled != src) {
                try {
                    scaled.recycle();
                } catch (Throwable ignored) {}
            }
        }
    }

    private static String extractNotificationTitle(Bundle extras) {
        if (extras == null) return "";
        String title = firstNonEmpty(
                charSeqToString(extras.getCharSequence(Notification.EXTRA_TITLE)),
                charSeqToString(extras.getCharSequence(Notification.EXTRA_TITLE_BIG))
        );
        return truncate(title, MAX_TITLE_LEN);
    }

    private static String extractNotificationText(Bundle extras, Notification notif) {
        String text = "";
        if (extras != null) {
            text = firstNonEmpty(
                    charSeqToString(extras.getCharSequence(Notification.EXTRA_BIG_TEXT)),
                    charSeqToString(extras.getCharSequence(Notification.EXTRA_TEXT)),
                    charSeqToString(extras.getCharSequence(Notification.EXTRA_SUB_TEXT)),
                    charSeqToString(extras.getCharSequence(Notification.EXTRA_INFO_TEXT)),
                    charSeqToString(extras.getCharSequence(Notification.EXTRA_SUMMARY_TEXT))
            );
        }
        if (text.isEmpty() && notif != null && notif.tickerText != null) {
            text = charSeqToString(notif.tickerText);
        }
        return truncate(text, MAX_TEXT_LEN);
    }

    private static String resolveAppName(Context context, String pkg, Map<String, String> cache) {
        if (pkg == null || pkg.isEmpty()) return "";
        if (cache != null && cache.containsKey(pkg)) {
            return cache.get(pkg);
        }
        String resolved = pkg;
        try {
            PackageManager pm = context.getPackageManager();
            ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
            CharSequence label = pm.getApplicationLabel(ai);
            if (label != null) {
                String s = label.toString().trim();
                if (!s.isEmpty()) {
                    resolved = s;
                }
            }
        } catch (Throwable ignored) {}
        if (cache != null) {
            cache.put(pkg, resolved);
        }
        return resolved;
    }

    private static String charSeqToString(CharSequence cs) {
        if (cs == null) return "";
        return cs.toString().trim();
    }

    private static String firstNonEmpty(String... values) {
        if (values == null) return "";
        for (String v : values) {
            if (v != null) {
                String t = v.trim();
                if (!t.isEmpty()) return t;
            }
        }
        return "";
    }

    private static String truncate(String s, int maxLen) {
        if (s == null) return "";
        if (s.length() <= maxLen) return s;
        return s.substring(0, maxLen);
    }
}
