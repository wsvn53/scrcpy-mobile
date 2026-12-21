package com.scrcpy.helper;

import android.content.ComponentName;
import android.content.Context;
import android.content.ContextWrapper;
import android.content.Intent;
import android.content.pm.ActivityInfo;
import android.content.pm.ApplicationInfo;
import android.content.pm.LauncherActivityInfo;
import android.content.pm.LauncherApps;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.content.res.AssetManager;
import android.content.res.Resources;
import android.content.res.XmlResourceParser;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.PorterDuff;
import android.graphics.PorterDuffXfermode;
import android.graphics.Rect;
import android.graphics.drawable.AdaptiveIconDrawable;
import android.graphics.drawable.BitmapDrawable;
import android.graphics.drawable.Drawable;
import android.net.Uri;
import android.os.Build;
import android.os.Looper;
import android.os.UserHandle;
import android.os.UserManager;
import android.provider.Settings;
import android.util.Base64;
import android.util.DisplayMetrics;

import org.xmlpull.v1.XmlPullParser;
import org.xmlpull.v1.XmlPullParserFactory;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * Lightweight Android-side companion DEX executed via `adb shell app_process`
 * (zero APK installation required).
 *
 * Capabilities:
 * 1. Enumerates primary + cloned/dual/work user profiles (e.g. ColorOS/MIUI user 999, user 10).
 * 2. Resolves real custom cloned-app aliases (e.g. ColorOS OplusMultiAppManager.getMultiAppAlias).
 * 3. Discovers active system/third-party icon packs (ColorOS UXIcon + ADW/Nova/Apex themes).
 * 4. Renders true home-screen icons (AdaptiveIcon, VectorDrawable, OEM theme icon packs,
 *    third-party appfilter.xml icon packs + iconback/iconmask/iconupon, and user clone badges)
 *    directly on Android via Canvas -> 112x112 PNG base64 stream.
 */
public final class AppHelperMain {

    private static final String[] ICON_PACK_ACTIONS = new String[]{
            "org.adw.launcher.THEMES",
            "com.novalauncher.THEME",
            "com.teslacoilsw.launcher.THEME",
            "com.gau.go.launcherex.theme",
            "com.anddoes.launcher.THEME",
            "org.adw.launcher.icons.ACTION_PICK_ICON",
            "com.dlto.atom.launcher.THEME",
            "com.sonymobile.home.ICON_PACK"
    };

    private static final int[] PROBE_CLONE_USER_IDS = new int[]{999, 10, 11, 12, 95, 128};

    private static final class UserRecord {
        final int userId;
        final String name;
        final UserHandle handle;

        UserRecord(int userId, String name, UserHandle handle) {
            this.userId = userId;
            this.name = name != null ? name : "";
            this.handle = handle;
        }
    }

    private static final class AppRecord {
        final int userId;
        final String packageName;
        final boolean isSystem;
        final String activityName;
        final String label;
        final String customAlias;
        final LauncherActivityInfo launcherInfo;
        final ApplicationInfo appInfo;

        AppRecord(int userId, String packageName, boolean isSystem, String activityName,
                  String label, String customAlias, LauncherActivityInfo launcherInfo,
                  ApplicationInfo appInfo) {
            this.userId = userId;
            this.packageName = packageName;
            this.isSystem = isSystem;
            this.activityName = activityName != null ? activityName : "";
            this.label = label != null ? label : "";
            this.customAlias = customAlias != null ? customAlias : "";
            this.launcherInfo = launcherInfo;
            this.appInfo = appInfo;
        }
    }

    private static final class IconPackMeta {
        final String packageName;
        final String displayName;
        boolean isActive;

        IconPackMeta(String packageName, String displayName, boolean isActive) {
            this.packageName = packageName;
            this.displayName = displayName;
            this.isActive = isActive;
        }
    }

    private static final class LoadedIconPack {
        final String packageName;
        final String displayName;
        final Resources resources;
        final Map<String, String> componentToDrawable = new HashMap<>();
        final Map<String, String> packageToDrawable = new HashMap<>();
        final List<String> iconBacks = new ArrayList<>();
        String iconMask;
        String iconUpon;
        float iconScale = 1.0f;

        LoadedIconPack(String packageName, String displayName, Resources resources) {
            this.packageName = packageName;
            this.displayName = displayName;
            this.resources = resources;
        }
    }

    public static void main(String[] args) {
        try {
            if (Looper.getMainLooper() == null) {
                Looper.prepareMainLooper();
            }
            Context ctx = createShellContext();
            if (ctx == null) {
                System.err.println("HELPER_ERR\tFailed to create Android system context");
                System.exit(1);
                return;
            }

            String cmd = (args != null && args.length > 0) ? args[0] : "list";
            Map<String, String> opts = parseOptions(args, 1);

            if ("list".equals(cmd)) {
                runList(ctx);
            } else if ("icons".equals(cmd)) {
                runIcons(ctx, opts);
            } else if ("both".equals(cmd)) {
                runList(ctx);
                runIcons(ctx, opts);
            } else {
                System.err.println("HELPER_ERR\tUnknown command: " + cmd);
                System.exit(2);
            }
            System.out.flush();
            System.exit(0);
        } catch (Throwable t) {
            System.err.println("HELPER_ERR\t" + t.getClass().getSimpleName() + ": " + t.getMessage());
            System.exit(1);
        }
    }

    private static Map<String, String> parseOptions(String[] args, int startIdx) {
        Map<String, String> map = new HashMap<>();
        if (args == null) return map;
        for (int i = startIdx; i < args.length; i++) {
            String arg = args[i];
            int eq = arg.indexOf('=');
            if (eq > 0) {
                map.put(arg.substring(0, eq), arg.substring(eq + 1));
            }
        }
        return map;
    }

    // MARK: - 1. System Context Bootstrap (matching scrcpy-server Workarounds/FakeContext)

    private static Context createShellContext() {
        try {
            Class<?> atClass = Class.forName("android.app.ActivityThread");
            Object activityThread = null;
            try {
                Method systemMain = atClass.getDeclaredMethod("systemMain");
                systemMain.setAccessible(true);
                activityThread = systemMain.invoke(null);
            } catch (Throwable ignored) {
                Method current = atClass.getDeclaredMethod("currentActivityThread");
                current.setAccessible(true);
                activityThread = current.invoke(null);
            }
            if (activityThread == null) return null;

            Method getSysCtx = atClass.getDeclaredMethod("getSystemContext");
            getSysCtx.setAccessible(true);
            Context sysCtx = (Context) getSysCtx.invoke(activityThread);
            if (sysCtx == null) return null;

            return new ContextWrapper(sysCtx) {
                @Override
                public String getPackageName() {
                    return "com.android.shell";
                }

                @Override
                public String getOpPackageName() {
                    return "com.android.shell";
                }
            };
        } catch (Throwable t) {
            return null;
        }
    }

    // MARK: - 2. List Users, Icon Packs & Apps (including Cloned Profiles + Custom Aliases)

    private static void runList(Context ctx) {
        System.out.println("HELPER_OK\t1");

        List<UserRecord> users = discoverUsers(ctx);
        Map<String, String> cloneAliases = discoverCloneAliases(ctx);
        Set<String> oplusClonePkgs = discoverOplusClonePackages(ctx);

        // If Oplus reports cloned packages, ensure user 999 exists in our user list
        if (!oplusClonePkgs.isEmpty() && !containsUser(users, 999)) {
            UserHandle h999 = userHandleOf(999);
            if (h999 != null) {
                users.add(new UserRecord(999, "MultiApp", h999));
            }
        }

        for (UserRecord u : users) {
            System.out.println("USER\t" + u.userId + "\t" + sanitizeSingleLine(u.name));
        }

        List<IconPackMeta> packs = discoverIconPacks(ctx);
        for (IconPackMeta pack : packs) {
            System.out.println("PACK\t" + pack.packageName + "\t"
                    + b64(pack.displayName) + "\t" + (pack.isActive ? "1" : "0"));
        }

        List<AppRecord> apps = collectApps(ctx, users, cloneAliases, oplusClonePkgs, false);
        for (AppRecord app : apps) {
            System.out.println("APP\t"
                    + app.userId + "\t"
                    + app.packageName + "\t"
                    + (app.isSystem ? "1" : "0") + "\t"
                    + sanitizeSingleLine(app.activityName) + "\t"
                    + b64(app.label) + "\t"
                    + b64(app.customAlias));
        }

        System.out.println("HELPER_END");
        System.out.flush();
    }

    // MARK: - 3. Render & Stream Real Home-Screen / Icon-Pack / Badged Icons

    private static void runIcons(Context ctx, Map<String, String> opts) {
        String mode = opts.getOrDefault("mode", "auto"); // auto | system | orig | custom:<pkg>
        int iconSize = 112;
        try {
            if (opts.containsKey("size")) {
                iconSize = Math.max(48, Math.min(192, Integer.parseInt(opts.get("size"))));
            }
        } catch (Throwable ignored) {}

        Set<String> filterPkgs = null;
        String pkgsParam = opts.get("pkgs");
        if (pkgsParam != null && !pkgsParam.isEmpty()) {
            filterPkgs = new HashSet<>(Arrays.asList(pkgsParam.split(",")));
        }

        boolean includeSystem = "1".equals(opts.get("system")) || "true".equalsIgnoreCase(opts.get("system"));

        List<UserRecord> users = discoverUsers(ctx);
        Map<String, String> cloneAliases = discoverCloneAliases(ctx);
        Set<String> oplusClonePkgs = discoverOplusClonePackages(ctx);
        if (!oplusClonePkgs.isEmpty() && !containsUser(users, 999)) {
            UserHandle h999 = userHandleOf(999);
            if (h999 != null) {
                users.add(new UserRecord(999, "MultiApp", h999));
            }
        }

        List<IconPackMeta> packs = discoverIconPacks(ctx);
        LoadedIconPack loadedPack = null;

        if (mode.startsWith("custom:")) {
            String targetPkg = mode.substring("custom:".length()).trim();
            if (!targetPkg.isEmpty()) {
                loadedPack = loadIconPack(ctx, targetPkg, findPackLabel(packs, targetPkg));
            }
        } else if ("auto".equals(mode)) {
            // 1. Prefer explicitly detected active third-party icon pack from OEM settings
            IconPackMeta active = null;
            for (IconPackMeta p : packs) {
                if (p.isActive) {
                    active = p;
                    break;
                }
            }
            if (active != null) {
                loadedPack = loadIconPack(ctx, active.packageName, active.displayName);
            }
        }

        String activePackPkg = loadedPack != null ? loadedPack.packageName : "";
        String activePackLabel = loadedPack != null ? loadedPack.displayName : "";
        System.out.println("HELPER_ICONS_BEGIN\t" + activePackPkg + "\t" + b64(activePackLabel));
        System.out.flush();

        PackageManager pm = ctx.getPackageManager();
        List<AppRecord> apps = collectApps(ctx, users, cloneAliases, oplusClonePkgs, false);

        // Pre-load icon pack mask/back/upon bitmaps once if present
        Bitmap backBmp = null;
        Bitmap maskBmp = null;
        Bitmap uponBmp = null;
        if (loadedPack != null) {
            if (!loadedPack.iconBacks.isEmpty()) {
                backBmp = loadDrawableBitmapFromPack(loadedPack, loadedPack.iconBacks.get(0), iconSize);
            }
            if (loadedPack.iconMask != null) {
                maskBmp = loadDrawableBitmapFromPack(loadedPack, loadedPack.iconMask, iconSize);
            }
            if (loadedPack.iconUpon != null) {
                uponBmp = loadDrawableBitmapFromPack(loadedPack, loadedPack.iconUpon, iconSize);
            }
        }

        boolean skipSystemTheme = "orig".equals(mode);

        for (AppRecord app : apps) {
            if (filterPkgs != null && !filterPkgs.contains(app.packageName)) {
                continue;
            }
            if (!includeSystem && app.isSystem && filterPkgs == null && app.userId == 0) {
                continue;
            }

            try {
                Bitmap rendered = renderAppIcon(
                        ctx, pm, app, loadedPack, backBmp, maskBmp, uponBmp, iconSize, skipSystemTheme
                );
                if (rendered != null) {
                    ByteArrayOutputStream baos = new ByteArrayOutputStream(4096);
                    rendered.compress(Bitmap.CompressFormat.PNG, 90, baos);
                    rendered.recycle();
                    String b64Png = Base64.encodeToString(baos.toByteArray(), Base64.NO_WRAP);
                    System.out.println("ICON\t" + app.userId + "\t" + app.packageName + "\t" + b64Png);
                    System.out.flush();
                }
            } catch (Throwable ignored) {
                // Skip individual bad drawable and continue streaming
            }
        }

        if (backBmp != null) backBmp.recycle();
        if (maskBmp != null) maskBmp.recycle();
        if (uponBmp != null) uponBmp.recycle();

        System.out.println("HELPER_ICONS_END");
        System.out.flush();
    }

    private static Bitmap renderAppIcon(
            Context ctx,
            PackageManager pm,
            AppRecord app,
            LoadedIconPack iconPack,
            Bitmap backBmp,
            Bitmap maskBmp,
            Bitmap uponBmp,
            int size,
            boolean skipSystemTheme
    ) {
        UserHandle userHandle = userHandleOf(app.userId);
        Drawable drawable = null;
        boolean fromThirdPartyPack = false;

        // Tier 1: Third-party Icon Pack direct match (renders PNG, WebP, VectorDrawable, AdaptiveIcon!)
        if (iconPack != null) {
            String drawableName = resolveIconPackDrawableName(iconPack, app.packageName, app.activityName);
            if (drawableName != null) {
                drawable = loadDrawableFromPack(iconPack, drawableName);
                if (drawable != null) {
                    fromThirdPartyPack = true;
                }
            }
        }

        // Tier 2: System Launcher / OEM Theme Engine (ColorOS UXIcon, MIUI, OneUI, AdaptiveIcon)
        if (drawable == null && !skipSystemTheme) {
            if (app.launcherInfo != null) {
                try {
                    // getBadgedIcon(0) invokes OEM launcher theme & icon-pack hooks + clone badge!
                    drawable = app.launcherInfo.getBadgedIcon(DisplayMetrics.DENSITY_XXHIGH);
                } catch (Throwable ignored) {}
                if (drawable == null) {
                    try {
                        drawable = app.launcherInfo.getIcon(DisplayMetrics.DENSITY_XXHIGH);
                    } catch (Throwable ignored) {}
                }
            }
            if (drawable == null && app.activityName != null && !app.activityName.isEmpty()) {
                try {
                    String act = app.activityName;
                    if (act.startsWith(".")) act = app.packageName + act;
                    if (act.contains("/")) {
                        int sl = act.indexOf('/');
                        String p = act.substring(0, sl);
                        String c = act.substring(sl + 1);
                        if (c.startsWith(".")) c = p + c;
                        drawable = pm.getActivityIcon(new ComponentName(p, c));
                    } else {
                        drawable = pm.getActivityIcon(new ComponentName(app.packageName, act));
                    }
                } catch (Throwable ignored) {}
            }
        }

        // Tier 3: ApplicationInfo icon
        if (drawable == null && app.appInfo != null) {
            try {
                if (skipSystemTheme) {
                    drawable = app.appInfo.loadUnbadgedIcon(pm);
                } else {
                    drawable = pm.getApplicationIcon(app.appInfo);
                }
            } catch (Throwable ignored) {}
        }
        if (drawable == null) {
            try {
                drawable = pm.getApplicationIcon(app.packageName);
            } catch (Throwable ignored) {}
        }

        if (drawable == null) return null;

        // Apply third-party icon pack mask (iconback/iconmask/iconupon) for unthemed icons
        Bitmap baseBitmap;
        if (!fromThirdPartyPack && iconPack != null && (backBmp != null || maskBmp != null || uponBmp != null)) {
            baseBitmap = compositeWithIconPackMask(drawable, backBmp, maskBmp, uponBmp, iconPack.iconScale, size);
        } else {
            baseBitmap = drawableToBitmap(drawable, size);
        }

        // If this is a cloned user (e.g. user 999) and the icon came from third-party pack or
        // unbadged PM query, badge it cleanly via PackageManager.getUserBadgedIcon if possible
        if (app.userId != 0 && userHandle != null && (fromThirdPartyPack || app.launcherInfo == null)) {
            try {
                Drawable badged = pm.getUserBadgedIcon(new BitmapDrawable(ctx.getResources(), baseBitmap), userHandle);
                if (badged != null) {
                    Bitmap badgedBmp = drawableToBitmap(badged, size);
                    if (badgedBmp != null) {
                        baseBitmap.recycle();
                        return badgedBmp;
                    }
                }
            } catch (Throwable ignored) {}
        }

        return baseBitmap;
    }

    private static Bitmap drawableToBitmap(Drawable drawable, int size) {
        if (drawable == null) return null;
        Bitmap out = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888);
        Canvas canvas = new Canvas(out);

        if (Build.VERSION.SDK_INT >= 26 && drawable instanceof AdaptiveIconDrawable) {
            drawable.setBounds(0, 0, size, size);
            drawable.draw(canvas);
            return out;
        }

        int dw = drawable.getIntrinsicWidth();
        int dh = drawable.getIntrinsicHeight();
        if (dw > 0 && dh > 0 && dw != dh) {
            float scale = Math.min((float) size / dw, (float) size / dh);
            int w = Math.max(1, Math.round(dw * scale));
            int h = Math.max(1, Math.round(dh * scale));
            int left = (size - w) / 2;
            int top = (size - h) / 2;
            drawable.setBounds(left, top, left + w, top + h);
        } else {
            drawable.setBounds(0, 0, size, size);
        }
        drawable.draw(canvas);
        return out;
    }

    private static Bitmap compositeWithIconPackMask(
            Drawable original,
            Bitmap backBmp,
            Bitmap maskBmp,
            Bitmap uponBmp,
            float scaleFactor,
            int size
    ) {
        float safeScale = (scaleFactor > 0.35f && scaleFactor <= 1.2f) ? scaleFactor : 0.78f;
        int innerSize = Math.max(24, Math.round(size * safeScale));
        Bitmap iconBmp = drawableToBitmap(original, innerSize);

        Bitmap out = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888);
        Canvas canvas = new Canvas(out);
        Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.FILTER_BITMAP_FLAG);

        if (backBmp != null) {
            canvas.drawBitmap(backBmp, null, new Rect(0, 0, size, size), paint);
        }

        int offset = (size - innerSize) / 2;
        if (maskBmp != null) {
            Bitmap masked = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888);
            Canvas mc = new Canvas(masked);
            mc.drawBitmap(iconBmp, offset, offset, paint);
            Paint maskPaint = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.FILTER_BITMAP_FLAG);
            maskPaint.setXfermode(new PorterDuffXfermode(PorterDuff.Mode.DST_OUT));
            mc.drawBitmap(maskBmp, null, new Rect(0, 0, size, size), maskPaint);
            canvas.drawBitmap(masked, 0, 0, paint);
            masked.recycle();
        } else {
            canvas.drawBitmap(iconBmp, offset, offset, paint);
        }
        iconBmp.recycle();

        if (uponBmp != null) {
            canvas.drawBitmap(uponBmp, null, new Rect(0, 0, size, size), paint);
        }
        return out;
    }

    // MARK: - 4. Multi-User & ColorOS / OEM Clone Discovery

    private static List<UserRecord> discoverUsers(Context ctx) {
        Map<Integer, UserRecord> map = new LinkedHashMap<>();
        UserHandle h0 = userHandleOf(0);
        map.put(0, new UserRecord(0, "Owner", h0));

        UserManager um = (UserManager) ctx.getSystemService(Context.USER_SERVICE);
        if (um != null) {
            // 1. UserManager.getUserProfiles()
            try {
                List<UserHandle> profiles = um.getUserProfiles();
                if (profiles != null) {
                    for (UserHandle uh : profiles) {
                        int uid = extractUserId(uh);
                        if (uid >= 0 && !map.containsKey(uid)) {
                            map.put(uid, new UserRecord(uid, uid == 999 ? "MultiApp" : "Profile " + uid, uh));
                        }
                    }
                }
            } catch (Throwable ignored) {}

            // 2. Hidden UserManager.getUsers() / getUsers(boolean)
            try {
                List<?> userInfos = null;
                try {
                    Method m = um.getClass().getMethod("getUsers");
                    userInfos = (List<?>) m.invoke(um);
                } catch (Throwable ignored) {
                    Method m = um.getClass().getMethod("getUsers", boolean.class);
                    userInfos = (List<?>) m.invoke(um, true);
                }
                if (userInfos != null) {
                    for (Object ui : userInfos) {
                        if (ui == null) continue;
                        int uid = getIntField(ui, "id", -1);
                        String name = getStringField(ui, "name", "");
                        if (uid >= 0) {
                            map.put(uid, new UserRecord(uid, name, userHandleOf(uid)));
                        }
                    }
                }
            } catch (Throwable ignored) {}
        }

        // 3. Probe common OEM dual-app user IDs (ColorOS 999, MIUI 999, Huawei 128, Samsung 95, Work 10)
        PackageManager pm = ctx.getPackageManager();
        for (int probeId : PROBE_CLONE_USER_IDS) {
            if (map.containsKey(probeId)) continue;
            if (hasAnyAppsInUser(ctx, pm, probeId)) {
                map.put(probeId, new UserRecord(probeId, probeId == 999 ? "MultiApp" : "User " + probeId, userHandleOf(probeId)));
            }
        }

        List<UserRecord> result = new ArrayList<>(map.values());
        Collections.sort(result, (a, b) -> Integer.compare(a.userId, b.userId));
        return result;
    }

    private static boolean hasAnyAppsInUser(Context ctx, PackageManager pm, int userId) {
        try {
            LauncherApps la = (LauncherApps) ctx.getSystemService(Context.LAUNCHER_APPS_SERVICE);
            UserHandle uh = userHandleOf(userId);
            if (la != null && uh != null) {
                List<LauncherActivityInfo> list = la.getActivityList(null, uh);
                if (list != null && !list.isEmpty()) return true;
            }
        } catch (Throwable ignored) {}
        try {
            Method m = pm.getClass().getMethod("getInstalledApplicationsAsUser", int.class, int.class);
            List<?> apps = (List<?>) m.invoke(pm, 0, userId);
            if (apps != null && !apps.isEmpty()) {
                for (Object o : apps) {
                    if (o instanceof ApplicationInfo) {
                        ApplicationInfo ai = (ApplicationInfo) o;
                        if ((ai.flags & ApplicationInfo.FLAG_SYSTEM) == 0) {
                            return true;
                        }
                    }
                }
            }
        } catch (Throwable ignored) {}
        return false;
    }

    private static Set<String> discoverOplusClonePackages(Context ctx) {
        Set<String> pkgs = new LinkedHashSet<>();
        String[] managerClasses = new String[]{
                "com.oplus.multiapp.OplusMultiAppManager",
                "oplus.content.pm.OplusMultiAppManager",
                "com.color.multiapp.ColorMultiAppManager"
        };
        for (String clsName : managerClasses) {
            try {
                Class<?> cls = Class.forName(clsName);
                Object mgr = cls.getMethod("getInstance").invoke(null);
                if (mgr == null) continue;
                try {
                    Object listObj = cls.getMethod("getMultiAppList", int.class).invoke(mgr, 0);
                    if (listObj instanceof List) {
                        for (Object item : (List<?>) listObj) {
                            if (item instanceof String && isValidPkg((String) item)) {
                                pkgs.add((String) item);
                            }
                        }
                    }
                } catch (Throwable ignored) {}
                try {
                    Object listObj = cls.getMethod("getMultiAppList").invoke(mgr);
                    if (listObj instanceof List) {
                        for (Object item : (List<?>) listObj) {
                            if (item instanceof String && isValidPkg((String) item)) {
                                pkgs.add((String) item);
                            }
                        }
                    }
                } catch (Throwable ignored) {}
            } catch (Throwable ignored) {}
        }

        // Also check Settings.Secure / Settings.System clone_app_list
        String[] keys = new String[]{"clone_app_list", "multi_app_list", "oplus_multi_app_list"};
        for (String k : keys) {
            String v = getSettingSafe(ctx, "secure", k);
            if (v == null || v.isEmpty()) v = getSettingSafe(ctx, "system", k);
            if (v != null && !v.isEmpty()) {
                for (String token : v.split("[;,\\s\\[\\]\"'{}:]+")) {
                    if (isValidPkg(token)) pkgs.add(token);
                }
            }
        }
        return pkgs;
    }

    /**
     * Resolves user-configured custom names for cloned apps (e.g. ColorOS "微信 大号").
     */
    private static Map<String, String> discoverCloneAliases(Context ctx) {
        Map<String, String> aliases = new HashMap<>();

        // 1. ColorOS / OnePlus OplusMultiAppManager reflection
        String[] managerClasses = new String[]{
                "com.oplus.multiapp.OplusMultiAppManager",
                "oplus.content.pm.OplusMultiAppManager",
                "com.color.multiapp.ColorMultiAppManager"
        };
        for (String clsName : managerClasses) {
            try {
                Class<?> cls = Class.forName(clsName);
                Object mgr = cls.getMethod("getInstance").invoke(null);
                if (mgr == null) continue;

                // Try getMultiAppConfig() -> inspect map fields / methods
                try {
                    Object cfg = cls.getMethod("getMultiAppConfig").invoke(mgr);
                    if (cfg != null) {
                        extractAliasMapFromObject(cfg, aliases);
                    }
                } catch (Throwable ignored) {}

                // Try querying getMultiAppAlias(pkg) for every known clone package
                Set<String> clonePkgs = discoverOplusClonePackages(ctx);
                for (String pkg : clonePkgs) {
                    String alias = invokeMultiAppAlias(cls, mgr, pkg);
                    if (alias != null && !alias.isEmpty() && !alias.equals(pkg)) {
                        aliases.put(pkg, alias);
                    }
                }
            } catch (Throwable ignored) {}
        }

        // 2. ColorOS MultiApp ContentProvider (best effort)
        try {
            Cursor c = ctx.getContentResolver().query(
                    Uri.parse("content://com.oplus.multiapp.provider/multiapp"),
                    null, null, null, null
            );
            if (c != null) {
                try {
                    int pkgCol = -1;
                    int aliasCol = -1;
                    String[] cols = c.getColumnNames();
                    for (int i = 0; i < cols.length; i++) {
                        String low = cols[i].toLowerCase(Locale.ROOT);
                        if (low.contains("pkg") || low.contains("package")) pkgCol = i;
                        if (low.contains("alias") || low.contains("rename") || low.contains("label") || low.contains("name")) {
                            if (!low.contains("package") && !low.contains("pkg")) aliasCol = i;
                        }
                    }
                    if (pkgCol >= 0 && aliasCol >= 0) {
                        while (c.moveToNext()) {
                            String pkg = c.getString(pkgCol);
                            String al = c.getString(aliasCol);
                            if (isValidPkg(pkg) && al != null && !al.trim().isEmpty() && !isValidPkg(al.trim())) {
                                aliases.put(pkg, al.trim());
                            }
                        }
                    }
                } finally {
                    c.close();
                }
            }
        } catch (Throwable ignored) {}

        // 3. Dynamically scan Settings.Secure & Settings.System for any multi-app / clone rename entries
        scanSettingsForCloneAliases(ctx, Settings.Secure.CONTENT_URI, aliases);
        scanSettingsForCloneAliases(ctx, Settings.System.CONTENT_URI, aliases);

        return aliases;
    }

    private static void scanSettingsForCloneAliases(Context ctx, Uri tableUri, Map<String, String> out) {
        try {
            Cursor c = ctx.getContentResolver().query(tableUri, new String[]{"name", "value"}, null, null, null);
            if (c == null) return;
            try {
                while (c.moveToNext()) {
                    String name = c.getString(0);
                    String val = c.getString(1);
                    if (name == null || val == null || val.isEmpty() || "null".equalsIgnoreCase(val)) continue;
                    String low = name.toLowerCase(Locale.ROOT);
                    if (low.contains("multi_app") || low.contains("multiapp") || low.contains("clone")
                            || low.contains("dual") || low.contains("parallel")) {
                        if (low.contains("rename") || low.contains("alias") || low.contains("name") || low.contains("label")) {
                            // Case A: key itself encodes package name, e.g. multi_app_rename_com.tencent.mm = 微信 大号
                            String pkgInKey = extractAnyPkgFromText(name);
                            if (pkgInKey != null && !isValidPkg(val.trim()) && !"0".equals(val.trim()) && !"1".equals(val.trim())) {
                                out.put(pkgInKey, val.trim());
                            } else {
                                parseKeyValueAliases(val, out);
                            }
                        } else if (val.contains("=") || val.contains(":")) {
                            parseKeyValueAliases(val, out);
                        }
                    }
                }
            } finally {
                c.close();
            }
        } catch (Throwable ignored) {}
    }

    private static String extractAnyPkgFromText(String text) {
        if (text == null) return null;
        for (String token : text.split("[^a-zA-Z0-9._]+")) {
            if (isValidPkg(token)) {
                int dots = 0;
                for (int i = 0; i < token.length(); i++) {
                    if (token.charAt(i) == '.') dots++;
                }
                if (dots >= 2) return token;
            }
        }
        return null;
    }

    private static String invokeMultiAppAlias(Class<?> cls, Object mgr, String pkg) {
        try {
            Object res = cls.getMethod("getMultiAppAlias", String.class).invoke(mgr, pkg);
            if (res instanceof String && !((String) res).trim().isEmpty()) {
                return ((String) res).trim();
            }
        } catch (Throwable ignored) {}
        try {
            Object res = cls.getMethod("getMultiAppAlias", String.class, int.class).invoke(mgr, pkg, 999);
            if (res instanceof String && !((String) res).trim().isEmpty()) {
                return ((String) res).trim();
            }
        } catch (Throwable ignored) {}
        return null;
    }

    private static void extractAliasMapFromObject(Object obj, Map<String, String> out) {
        for (Method m : obj.getClass().getMethods()) {
            if (m.getParameterTypes().length == 0 && Map.class.isAssignableFrom(m.getReturnType())) {
                try {
                    Object res = m.invoke(obj);
                    if (res instanceof Map) {
                        for (Map.Entry<?, ?> e : ((Map<?, ?>) res).entrySet()) {
                            if (e.getKey() instanceof String && e.getValue() instanceof String) {
                                String k = ((String) e.getKey()).trim();
                                String v = ((String) e.getValue()).trim();
                                if (isValidPkg(k) && !v.isEmpty() && !isValidPkg(v)) {
                                    out.put(k, v);
                                }
                            }
                        }
                    }
                } catch (Throwable ignored) {}
            }
        }
    }

    private static void parseKeyValueAliases(String raw, Map<String, String> out) {
        String trimmed = raw.trim();
        if (trimmed.startsWith("{") && trimmed.endsWith("}")) {
            trimmed = trimmed.substring(1, trimmed.length() - 1);
        }
        for (String part : trimmed.split("[,;\n]+")) {
            String clean = part.trim().replace("\"", "");
            int sep = clean.indexOf('=');
            if (sep < 0) sep = clean.indexOf(':');
            if (sep > 0) {
                String k = clean.substring(0, sep).trim();
                String v = clean.substring(sep + 1).trim();
                if (isValidPkg(k) && !v.isEmpty() && !isValidPkg(v)) {
                    out.put(k, v);
                }
            }
        }
    }

    // MARK: - 5. App Collection Across All Users

    private static List<AppRecord> collectApps(
            Context ctx,
            List<UserRecord> users,
            Map<String, String> cloneAliases,
            Set<String> oplusClonePkgs,
            boolean thirdPartyOnly
    ) {
        PackageManager pm = ctx.getPackageManager();
        LauncherApps launcherApps = (LauncherApps) ctx.getSystemService(Context.LAUNCHER_APPS_SERVICE);

        // Build primary user app map first so clones inherit launcher activity & label cleanly
        Map<String, AppRecord> primaryByPkg = new LinkedHashMap<>();
        List<AppRecord> allApps = new ArrayList<>();

        for (UserRecord user : users) {
            Map<String, AppRecord> perUser = new LinkedHashMap<>();

            // Method A: LauncherApps.getActivityList(null, userHandle) — exact desktop app list!
            if (launcherApps != null && user.handle != null) {
                try {
                    List<LauncherActivityInfo> list = launcherApps.getActivityList(null, user.handle);
                    if (list != null) {
                        for (LauncherActivityInfo info : list) {
                            ApplicationInfo ai = info.getApplicationInfo();
                            if (ai == null || ai.packageName == null) continue;
                            String pkg = ai.packageName;
                            if (perUser.containsKey(pkg)) continue;
                            boolean isSys = (ai.flags & ApplicationInfo.FLAG_SYSTEM) != 0;
                            if (thirdPartyOnly && isSys) continue;

                            String label = safeStr(info.getLabel());
                            if (label.isEmpty()) label = safeStr(pm.getApplicationLabel(ai));
                            ComponentName cn = info.getComponentName();
                            String act = cn != null ? cn.flattenToShortString() : "";

                            String alias = "";
                            if (user.userId != 0) {
                                alias = resolveCloneAlias(ctx, pkg, label, primaryByPkg.get(pkg), cloneAliases);
                            }

                            AppRecord rec = new AppRecord(user.userId, pkg, isSys, act, label, alias, info, ai);
                            perUser.put(pkg, rec);
                        }
                    }
                } catch (Throwable ignored) {}
            }

            // Method B: Fallback for primary user via PackageManager.queryIntentActivities
            if (user.userId == 0 && perUser.isEmpty()) {
                Intent mainIntent = new Intent(Intent.ACTION_MAIN, null);
                mainIntent.addCategory(Intent.CATEGORY_LAUNCHER);
                List<ResolveInfo> resolved = pm.queryIntentActivities(mainIntent, 0);
                if (resolved != null) {
                    for (ResolveInfo ri : resolved) {
                        ActivityInfo actInfo = ri.activityInfo;
                        if (actInfo == null || actInfo.packageName == null) continue;
                        String pkg = actInfo.packageName;
                        if (perUser.containsKey(pkg)) continue;
                        ApplicationInfo ai = actInfo.applicationInfo;
                        boolean isSys = ai != null && (ai.flags & ApplicationInfo.FLAG_SYSTEM) != 0;
                        String label = safeStr(ri.loadLabel(pm));
                        String act = pkg + "/" + actInfo.name;
                        perUser.put(pkg, new AppRecord(0, pkg, isSys, act, label, "", null, ai));
                    }
                }
            }

            // Method C: For cloned users (e.g. user 999), supplement via getInstalledApplicationsAsUser
            // and Oplus clone list in case LauncherApps filtered out secondary profile under UID 2000
            if (user.userId != 0) {
                Set<String> extraClonePkgs = new LinkedHashSet<>();
                if (user.userId == 999) {
                    extraClonePkgs.addAll(oplusClonePkgs);
                }
                try {
                    Method m = pm.getClass().getMethod("getInstalledApplicationsAsUser", int.class, int.class);
                    List<?> installed = (List<?>) m.invoke(pm, 0, user.userId);
                    if (installed != null) {
                        for (Object o : installed) {
                            if (o instanceof ApplicationInfo) {
                                ApplicationInfo ai = (ApplicationInfo) o;
                                boolean isSys = (ai.flags & ApplicationInfo.FLAG_SYSTEM) != 0;
                                // Include third-party apps (or apps that exist as launchable in primary user)
                                if (!isSys && primaryByPkg.containsKey(ai.packageName)) {
                                    extraClonePkgs.add(ai.packageName);
                                }
                            }
                        }
                    }
                } catch (Throwable ignored) {}

                for (String pkg : extraClonePkgs) {
                    if (perUser.containsKey(pkg)) continue;
                    AppRecord primary = primaryByPkg.get(pkg);
                    ApplicationInfo ai = primary != null ? primary.appInfo : null;
                    if (ai == null) {
                        try {
                            ai = pm.getApplicationInfo(pkg, 0);
                        } catch (Throwable ignored) {}
                    }
                    String baseLabel = primary != null ? primary.label : (ai != null ? safeStr(pm.getApplicationLabel(ai)) : pkg);
                    String act = primary != null ? primary.activityName : "";
                    boolean isSys = primary != null && primary.isSystem;
                    String alias = resolveCloneAlias(ctx, pkg, baseLabel, primary, cloneAliases);
                    perUser.put(pkg, new AppRecord(user.userId, pkg, isSys, act, baseLabel, alias, null, ai));
                }
            }

            if (user.userId == 0) {
                primaryByPkg.putAll(perUser);
            }
            allApps.addAll(perUser.values());
        }

        return allApps;
    }

    private static String resolveCloneAlias(
            Context ctx,
            String pkg,
            String launcherLabel,
            AppRecord primary,
            Map<String, String> cloneAliases
    ) {
        String known = cloneAliases.get(pkg);
        if (known != null && !known.isEmpty()) return known;

        // Try direct OplusMultiAppManager query for this specific package on-demand
        String[] managerClasses = new String[]{
                "com.oplus.multiapp.OplusMultiAppManager",
                "oplus.content.pm.OplusMultiAppManager",
                "com.color.multiapp.ColorMultiAppManager"
        };
        for (String clsName : managerClasses) {
            try {
                Class<?> cls = Class.forName(clsName);
                Object mgr = cls.getMethod("getInstance").invoke(null);
                if (mgr != null) {
                    String a = invokeMultiAppAlias(cls, mgr, pkg);
                    if (a != null && !a.isEmpty() && !a.equals(pkg)) {
                        cloneAliases.put(pkg, a);
                        return a;
                    }
                }
            } catch (Throwable ignored) {}
        }

        // If LauncherApps returned a distinct label vs primary user (e.g. "微信 大号" vs "微信"), preserve it!
        if (primary != null && launcherLabel != null && !launcherLabel.isEmpty()
                && !launcherLabel.equals(primary.label)) {
            return launcherLabel;
        }
        return "";
    }

    // MARK: - 6. Icon Pack Discovery & Android-Native `appfilter.xml` Loading

    private static List<IconPackMeta> discoverIconPacks(Context ctx) {
        PackageManager pm = ctx.getPackageManager();
        Map<String, IconPackMeta> found = new LinkedHashMap<>();

        for (String action : ICON_PACK_ACTIONS) {
            try {
                Intent intent = new Intent(action);
                List<ResolveInfo> list = pm.queryIntentActivities(intent, 0);
                if (list == null) continue;
                for (ResolveInfo ri : list) {
                    if (ri.activityInfo == null || ri.activityInfo.packageName == null) continue;
                    String pkg = ri.activityInfo.packageName;
                    if (found.containsKey(pkg)) continue;
                    String label = "";
                    try {
                        ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
                        label = safeStr(pm.getApplicationLabel(ai));
                    } catch (Throwable ignored) {}
                    if (label.isEmpty()) label = safeStr(ri.loadLabel(pm));
                    if (label.isEmpty()) label = pkg;
                    found.put(pkg, new IconPackMeta(pkg, label, false));
                }
            } catch (Throwable ignored) {}
        }

        String activeHintPkg = detectActiveThirdPartyIconPackPackage(ctx, found.keySet());
        if (activeHintPkg != null && !activeHintPkg.isEmpty()) {
            IconPackMeta existing = found.get(activeHintPkg);
            if (existing != null) {
                existing.isActive = true;
            } else {
                try {
                    ApplicationInfo ai = pm.getApplicationInfo(activeHintPkg, 0);
                    String label = safeStr(pm.getApplicationLabel(ai));
                    found.put(activeHintPkg, new IconPackMeta(activeHintPkg, label.isEmpty() ? activeHintPkg : label, true));
                } catch (Throwable ignored) {}
            }
        }

        return new ArrayList<>(found.values());
    }

    /**
     * Checks OEM settings (ColorOS / OnePlus / OxygenOS / Lawnchair / Nova / MIUI) for
     * the currently active third-party icon pack package name by scanning both known keys
     * and all Settings.System / Settings.Secure rows matching icon/theme/uxicon.
     */
    private static String detectActiveThirdPartyIconPackPackage(Context ctx, Set<String> knownPackPackages) {
        PackageManager pm = ctx.getPackageManager();
        Uri[] tables = new Uri[]{Settings.System.CONTENT_URI, Settings.Secure.CONTENT_URI};
        for (Uri tableUri : tables) {
            try {
                Cursor c = ctx.getContentResolver().query(tableUri, new String[]{"name", "value"}, null, null, null);
                if (c == null) continue;
                try {
                    while (c.moveToNext()) {
                        String name = c.getString(0);
                        String val = c.getString(1);
                        if (name == null || val == null || val.isEmpty() || "null".equalsIgnoreCase(val)) continue;
                        String low = name.toLowerCase(Locale.ROOT);
                        if (!(low.contains("icon") || low.contains("uxicon") || low.contains("theme"))) continue;

                        // Priority 1: matches a discovered icon pack package directly
                        for (String packPkg : knownPackPackages) {
                            if (val.contains(packPkg)) {
                                return packPkg;
                            }
                        }
                        // Priority 2: explicit icon_pack key containing any installed third-party package
                        if (low.contains("icon_pack") || low.contains("iconpack") || low.contains("ux_icon_theme")) {
                            String candidate = extractInstalledPackageFromValue(pm, val);
                            if (candidate != null) {
                                return candidate;
                            }
                        }
                    }
                } finally {
                    c.close();
                }
            } catch (Throwable ignored) {}
        }
        return null;
    }

    private static String extractInstalledPackageFromValue(PackageManager pm, String raw) {
        String trimmed = raw.trim();
        if (isValidPkg(trimmed) && isPackageInstalled(pm, trimmed)) {
            return trimmed;
        }
        // Scan tokens inside JSON / config strings for an installed non-system package name
        for (String token : trimmed.split("[^a-zA-Z0-9._]+")) {
            if (isValidPkg(token) && !token.startsWith("android.") && !token.startsWith("com.android.")
                    && !token.startsWith("com.oplus.") && !token.startsWith("com.oppo.")) {
                if (isPackageInstalled(pm, token)) {
                    return token;
                }
            }
        }
        return null;
    }

    private static boolean isPackageInstalled(PackageManager pm, String pkg) {
        try {
            pm.getPackageInfo(pkg, 0);
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    private static LoadedIconPack loadIconPack(Context ctx, String packPkg, String displayName) {
        try {
            PackageManager pm = ctx.getPackageManager();
            Resources res = pm.getResourcesForApplication(packPkg);
            LoadedIconPack pack = new LoadedIconPack(packPkg, displayName != null ? displayName : packPkg, res);

            // 1. Try compiled res/xml/appfilter.xml (supports AAPT2 binary XML natively!)
            int xmlId = res.getIdentifier("appfilter", "xml", packPkg);
            if (xmlId != 0) {
                XmlResourceParser xrp = res.getXml(xmlId);
                try {
                    parseAppFilter(xrp, pack);
                } finally {
                    xrp.close();
                }
            }

            // 2. Also try assets/appfilter.xml if still empty
            if (pack.componentToDrawable.isEmpty() && pack.packageToDrawable.isEmpty()) {
                AssetManager am = res.getAssets();
                String[] assetPaths = new String[]{"appfilter.xml", "theme/appfilter.xml", "xml/appfilter.xml"};
                for (String path : assetPaths) {
                    try (InputStream is = am.open(path)) {
                        XmlPullParserFactory factory = XmlPullParserFactory.newInstance();
                        XmlPullParser parser = factory.newPullParser();
                        parser.setInput(is, "UTF-8");
                        parseAppFilter(parser, pack);
                        if (!pack.componentToDrawable.isEmpty() || !pack.packageToDrawable.isEmpty()) {
                            break;
                        }
                    } catch (Throwable ignored) {}
                }
            }

            return pack;
        } catch (Throwable t) {
            return null;
        }
    }

    private static void parseAppFilter(XmlPullParser parser, LoadedIconPack pack) throws Exception {
        int eventType = parser.getEventType();
        while (eventType != XmlPullParser.END_DOCUMENT) {
            if (eventType == XmlPullParser.START_TAG) {
                String tag = parser.getName();
                if ("item".equalsIgnoreCase(tag)) {
                    String comp = parser.getAttributeValue(null, "component");
                    String pkgAttr = parser.getAttributeValue(null, "package");
                    String drawable = parser.getAttributeValue(null, "drawable");
                    if (drawable != null && !drawable.isEmpty()) {
                        if (comp != null && !comp.isEmpty()) {
                            String clean = comp.trim();
                            if (clean.startsWith("ComponentInfo{") && clean.endsWith("}")) {
                                clean = clean.substring("ComponentInfo{".length(), clean.length() - 1);
                            }
                            String lowerComp = clean.toLowerCase(Locale.ROOT);
                            pack.componentToDrawable.put(lowerComp, drawable);
                            int sl = lowerComp.indexOf('/');
                            if (sl > 0) {
                                String pkg = lowerComp.substring(0, sl);
                                if (!pack.packageToDrawable.containsKey(pkg)) {
                                    pack.packageToDrawable.put(pkg, drawable);
                                }
                            }
                        } else if (pkgAttr != null && !pkgAttr.isEmpty()) {
                            String lowerPkg = pkgAttr.trim().toLowerCase(Locale.ROOT);
                            if (!pack.packageToDrawable.containsKey(lowerPkg)) {
                                pack.packageToDrawable.put(lowerPkg, drawable);
                            }
                        }
                    }
                } else if ("iconback".equalsIgnoreCase(tag)) {
                    for (int i = 0; i < parser.getAttributeCount(); i++) {
                        String val = parser.getAttributeValue(i);
                        if (val != null && !val.isEmpty()) pack.iconBacks.add(val);
                    }
                } else if ("iconmask".equalsIgnoreCase(tag)) {
                    String val = parser.getAttributeValue(null, "img1");
                    if (val == null && parser.getAttributeCount() > 0) val = parser.getAttributeValue(0);
                    if (val != null && !val.isEmpty()) pack.iconMask = val;
                } else if ("iconupon".equalsIgnoreCase(tag)) {
                    String val = parser.getAttributeValue(null, "img1");
                    if (val == null && parser.getAttributeCount() > 0) val = parser.getAttributeValue(0);
                    if (val != null && !val.isEmpty()) pack.iconUpon = val;
                } else if ("scale".equalsIgnoreCase(tag)) {
                    String val = parser.getAttributeValue(null, "factor");
                    if (val != null) {
                        try {
                            pack.iconScale = Float.parseFloat(val);
                        } catch (Throwable ignored) {}
                    }
                }
            }
            eventType = parser.next();
        }
    }

    private static String resolveIconPackDrawableName(LoadedIconPack pack, String pkg, String activity) {
        if (activity != null && !activity.isEmpty()) {
            String fullComp;
            if (activity.contains("/")) {
                int sl = activity.indexOf('/');
                String p = activity.substring(0, sl);
                String c = activity.substring(sl + 1);
                if (c.startsWith(".")) c = p + c;
                fullComp = p + "/" + c;
            } else if (activity.startsWith(".")) {
                fullComp = pkg + "/" + pkg + activity;
            } else {
                fullComp = pkg + "/" + activity;
            }
            String d = pack.componentToDrawable.get(fullComp.toLowerCase(Locale.ROOT));
            if (d != null) return d;
        }
        String d = pack.packageToDrawable.get(pkg.toLowerCase(Locale.ROOT));
        if (d != null) return d;

        // Fallback: underscore convention (e.g. com_tencent_mm)
        String underscored = pkg.toLowerCase(Locale.ROOT).replace('.', '_');
        if (pack.resources.getIdentifier(underscored, "drawable", pack.packageName) != 0) {
            return underscored;
        }
        return null;
    }

    private static Drawable loadDrawableFromPack(LoadedIconPack pack, String name) {
        try {
            int resId = pack.resources.getIdentifier(name, "drawable", pack.packageName);
            if (resId == 0) {
                resId = pack.resources.getIdentifier(name, "mipmap", pack.packageName);
            }
            if (resId == 0) return null;
            return pack.resources.getDrawable(resId, null);
        } catch (Throwable t) {
            return null;
        }
    }

    private static Bitmap loadDrawableBitmapFromPack(LoadedIconPack pack, String name, int size) {
        Drawable d = loadDrawableFromPack(pack, name);
        return d != null ? drawableToBitmap(d, size) : null;
    }

    // MARK: - 7. Reflection & Utility Helpers

    private static UserHandle userHandleOf(int userId) {
        try {
            Method m = UserHandle.class.getMethod("of", int.class);
            return (UserHandle) m.invoke(null, userId);
        } catch (Throwable ignored) {}
        try {
            Constructor<UserHandle> ctor = UserHandle.class.getDeclaredConstructor(int.class);
            ctor.setAccessible(true);
            return ctor.newInstance(userId);
        } catch (Throwable ignored) {}
        return null;
    }

    private static int extractUserId(UserHandle uh) {
        if (uh == null) return -1;
        try {
            Method m = UserHandle.class.getMethod("getIdentifier");
            return (Integer) m.invoke(uh);
        } catch (Throwable ignored) {}
        try {
            String s = uh.toString(); // "UserHandle{999}"
            int l = s.indexOf('{');
            int r = s.indexOf('}');
            if (l >= 0 && r > l) {
                return Integer.parseInt(s.substring(l + 1, r));
            }
        } catch (Throwable ignored) {}
        return -1;
    }

    private static boolean containsUser(List<UserRecord> users, int uid) {
        for (UserRecord u : users) {
            if (u.userId == uid) return true;
        }
        return false;
    }

    private static String findPackLabel(List<IconPackMeta> packs, String pkg) {
        for (IconPackMeta p : packs) {
            if (p.packageName.equals(pkg)) return p.displayName;
        }
        return pkg;
    }

    private static String getSettingSafe(Context ctx, String table, String key) {
        try {
            if ("secure".equals(table)) {
                return Settings.Secure.getString(ctx.getContentResolver(), key);
            } else if ("global".equals(table)) {
                return Settings.Global.getString(ctx.getContentResolver(), key);
            } else {
                return Settings.System.getString(ctx.getContentResolver(), key);
            }
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static int getIntField(Object obj, String name, int def) {
        try {
            Field f = obj.getClass().getField(name);
            return f.getInt(obj);
        } catch (Throwable t) {
            return def;
        }
    }

    private static String getStringField(Object obj, String name, String def) {
        try {
            Field f = obj.getClass().getField(name);
            Object v = f.get(obj);
            return v != null ? v.toString() : def;
        } catch (Throwable t) {
            return def;
        }
    }

    private static boolean isValidPkg(String s) {
        if (s == null || s.length() < 3 || !s.contains(".") || s.contains(" ")) return false;
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            boolean ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
                    || (c >= '0' && c <= '9') || c == '.' || c == '_';
            if (!ok) return false;
        }
        return true;
    }

    private static String safeStr(CharSequence cs) {
        return cs == null ? "" : cs.toString().trim();
    }

    private static String sanitizeSingleLine(String s) {
        if (s == null) return "";
        return s.replace('\t', ' ').replace('\n', ' ').replace('\r', ' ').trim();
    }

    private static String b64(String s) {
        if (s == null || s.isEmpty()) return "";
        return Base64.encodeToString(s.getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP);
    }
}
