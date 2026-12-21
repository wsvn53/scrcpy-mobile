package com.scrcpy.helper;

import android.annotation.SuppressLint;
import android.app.Application;
import android.app.Instrumentation;
import android.content.AttributionSource;
import android.content.ComponentName;
import android.content.Context;
import android.content.ContextWrapper;
import android.content.Intent;
import android.content.pm.ActivityInfo;
import android.content.pm.ApplicationInfo;
import android.content.pm.LauncherActivityInfo;
import android.content.pm.LauncherApps;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.content.res.AssetManager;
import android.content.res.Resources;
import android.content.res.XmlResourceParser;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.PorterDuff;
import android.graphics.PorterDuffXfermode;
import android.graphics.Rect;
import android.graphics.RectF;
import android.graphics.drawable.AdaptiveIconDrawable;
import android.graphics.drawable.BitmapDrawable;
import android.graphics.drawable.Drawable;
import android.os.Build;
import android.os.Looper;
import android.os.Process;
import android.os.UserHandle;
import android.os.UserManager;
import android.util.Base64;
import android.util.DisplayMetrics;

import org.xmlpull.v1.XmlPullParser;
import org.xmlpull.v1.XmlPullParserFactory;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.io.InputStreamReader;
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
import java.util.Properties;
import java.util.Set;

/**
 * Lightweight Android-side companion DEX executed via `adb shell app_process`
 * (zero APK installation required).
 *
 * Uses scrcpy's battle-tested `ActivityThread` + `ConfigurationController` + `FakeContext`
 * bootstrap so it works reliably on Android 8..16 (including ColorOS 14/15/16, OnePlus,
 * Xiaomi HyperOS, Samsung OneUI, Pixel).
 *
 * Capabilities:
 * 1. Multi-user & cloned/dual app discovery (primary user 0, ColorOS/MIUI user 999, work 10...).
 * 2. Real cloned-app custom names (e.g. ColorOS "微信 大号") via:
 *    - `PackageManager.getUserBadgedLabel(label, userHandle)` (official API hooked by OEMs!),
 *    - `LauncherActivityInfo.getLabel()`,
 *    - Dynamic reflection across `OplusMultiAppManager` / `ColorMultiAppManager` alias & map methods,
 *    - `sh -c settings list` & `dumpsys` shell queries (never blocked by ContentResolver restrictions).
 * 3. True home-screen icon rendering matching installed icon packs & OEM desktop themes:
 *    - ColorOS `/data/oplus/uxicons/choose/<pkg>.png` & `<pkg>.cfg` per-app overrides,
 *    - Full appfilter.xml scan across ALL installed packages (catches icon packs without ADW intents!),
 *    - Active third-party icon pack detection via `settings list system/secure` + `.cfg` files,
 *    - ColorOS `/data/oplus/uxicons/<pkg>/recbg.png + recfg.png` (ART+) & `/data/theme/icons/`,
 *    - `LauncherActivityInfo.getBadgedIcon` / `PackageManager` + ColorOS `key_ux_icon_config` corner radius.
 */
@SuppressLint("PrivateApi,DiscouragedPrivateApi,SoonBlockedPrivateApi,BlockedPrivateApi")
public final class AppHelperMain {

    private static final String SHELL_PACKAGE = "com.android.shell";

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

    private static final String OPLUS_UX_CHOOSE_DIR = "/data/oplus/uxicons/choose";
    private static final String OPLUS_UX_BASE_DIR = "/data/oplus/uxicons";
    private static final String[] OEM_THEME_ICON_DIRS = new String[]{
            "/data/theme/icons",
            "/data/oplus/theme/icons",
            "/data/system/theme/icons"
    };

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

    private static final class ChooseOverride {
        final String iconPackPkg;
        final String drawableName;
        final File pngFile;

        ChooseOverride(String iconPackPkg, String drawableName, File pngFile) {
            this.iconPackPkg = iconPackPkg;
            this.drawableName = drawableName;
            this.pngFile = pngFile;
        }
    }

    private static final class ShellSettingsCache {
        final Map<String, String> allSettings = new LinkedHashMap<>();
        final String rawDump;

        ShellSettingsCache(Map<String, String> allSettings, String rawDump) {
            this.allSettings.putAll(allSettings);
            this.rawDump = rawDump;
        }

        String get(String key) {
            return allSettings.get(key);
        }
    }

    public static void main(String[] args) {
        try {
            if (Looper.getMainLooper() == null) {
                Looper.prepareMainLooper();
            }
            Context ctx = bootstrapScrcpyStyleContext();
            if (ctx == null) {
                System.err.println("HELPER_ERR\tFailed to bootstrap Android context");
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

    // MARK: - 1. Battle-Tested scrcpy-style ActivityThread + FakeContext Bootstrap

    private static Context bootstrapScrcpyStyleContext() {
        try {
            Class<?> atClass = Class.forName("android.app.ActivityThread");
            Constructor<?> atCtor = atClass.getDeclaredConstructor();
            atCtor.setAccessible(true);
            Object activityThread = atCtor.newInstance();

            Field sCurrentField = atClass.getDeclaredField("sCurrentActivityThread");
            sCurrentField.setAccessible(true);
            sCurrentField.set(null, activityThread);

            Field mSysField = atClass.getDeclaredField("mSystemThread");
            mSysField.setAccessible(true);
            mSysField.setBoolean(activityThread, true);

            // Android 12+ ConfigurationController (required before getSystemContext on ColorOS/Samsung/Pixel)
            if (Build.VERSION.SDK_INT >= 31) {
                try {
                    Class<?> ccClass = Class.forName("android.app.ConfigurationController");
                    Class<?> atiClass = Class.forName("android.app.ActivityThreadInternal");
                    Constructor<?> ccCtor = ccClass.getDeclaredConstructor(atiClass);
                    ccCtor.setAccessible(true);
                    Object cc = ccCtor.newInstance(activityThread);
                    Field ccField = atClass.getDeclaredField("mConfigurationController");
                    ccField.setAccessible(true);
                    ccField.set(activityThread, cc);
                } catch (Throwable ignored) {}
            }

            // Fill AppBindData with com.android.shell
            try {
                Class<?> abdClass = Class.forName("android.app.ActivityThread$AppBindData");
                Constructor<?> abdCtor = abdClass.getDeclaredConstructor();
                abdCtor.setAccessible(true);
                Object abd = abdCtor.newInstance();
                ApplicationInfo ai = new ApplicationInfo();
                ai.packageName = SHELL_PACKAGE;
                Field appInfoField = abdClass.getDeclaredField("appInfo");
                appInfoField.setAccessible(true);
                appInfoField.set(abd, ai);
                Field mBoundField = atClass.getDeclaredField("mBoundApplication");
                mBoundField.setAccessible(true);
                mBoundField.set(activityThread, abd);
            } catch (Throwable ignored) {}

            Method getSysCtx = atClass.getDeclaredMethod("getSystemContext");
            getSysCtx.setAccessible(true);
            Context sysCtx = (Context) getSysCtx.invoke(activityThread);
            if (sysCtx == null) return null;

            Context fakeCtx = new ShellFakeContext(sysCtx);

            // Bind mInitialApplication = Application(fakeCtx)
            try {
                Application app = Instrumentation.newApplication(Application.class, fakeCtx);
                Field mInitField = atClass.getDeclaredField("mInitialApplication");
                mInitField.setAccessible(true);
                mInitField.set(activityThread, app);
            } catch (Throwable ignored) {}

            return fakeCtx;
        } catch (Throwable primaryErr) {
            // Fallback to ActivityThread.systemMain() for older OEMs
            try {
                Class<?> atClass = Class.forName("android.app.ActivityThread");
                Method sysMain = atClass.getDeclaredMethod("systemMain");
                sysMain.setAccessible(true);
                Object at = sysMain.invoke(null);
                if (at == null) return null;
                Method getSysCtx = atClass.getDeclaredMethod("getSystemContext");
                getSysCtx.setAccessible(true);
                Context sysCtx = (Context) getSysCtx.invoke(at);
                return sysCtx != null ? new ShellFakeContext(sysCtx) : null;
            } catch (Throwable ignored) {
                return null;
            }
        }
    }

    private static final class ShellFakeContext extends ContextWrapper {
        ShellFakeContext(Context base) {
            super(base);
        }

        @Override
        public String getPackageName() {
            return SHELL_PACKAGE;
        }

        @Override
        public String getOpPackageName() {
            return SHELL_PACKAGE;
        }

        @Override
        public Context getApplicationContext() {
            return this;
        }

        @Override
        public AttributionSource getAttributionSource() {
            if (Build.VERSION.SDK_INT >= 31) {
                return new AttributionSource.Builder(Process.SHELL_UID)
                        .setPackageName(SHELL_PACKAGE)
                        .build();
            }
            return super.getAttributionSource();
        }

        public int getDeviceId() {
            return 0;
        }
    }

    // MARK: - 2. Shell-based Settings Reader (100% Reliable on Android 8..16 UID 2000)

    private static ShellSettingsCache loadShellSettings() {
        String dump = runSh("settings list system 2>/dev/null; echo '---SEC---'; settings list secure 2>/dev/null; echo '---GLB---'; settings list global 2>/dev/null");
        Map<String, String> map = new LinkedHashMap<>();
        if (dump != null) {
            for (String line : dump.split("\n")) {
                int eq = line.indexOf('=');
                if (eq > 0) {
                    String k = line.substring(0, eq).trim();
                    String v = line.substring(eq + 1).trim();
                    if (!k.isEmpty() && !v.isEmpty() && !"null".equalsIgnoreCase(v)) {
                        map.put(k, v);
                    }
                }
            }
        }
        return new ShellSettingsCache(map, dump != null ? dump : "");
    }

    private static String runSh(String script) {
        try {
            ProcessBuilder pb = new ProcessBuilder("sh", "-c", script);
            pb.redirectErrorStream(false);
            java.lang.Process p = pb.start();
            StringBuilder sb = new StringBuilder();
            try (BufferedReader br = new BufferedReader(
                    new InputStreamReader(p.getInputStream(), StandardCharsets.UTF_8))) {
                String line;
                int totalChars = 0;
                while ((line = br.readLine()) != null) {
                    sb.append(line).append('\n');
                    totalChars += line.length() + 1;
                    if (totalChars > 512 * 1024) break;
                }
            }
            p.waitFor();
            return sb.toString();
        } catch (Throwable t) {
            return "";
        }
    }

    // MARK: - 3. List Users, Icon Packs & Apps (including Cloned Profiles + Real Custom Aliases)

    private static void runList(Context ctx) {
        System.out.println("HELPER_OK\t2");

        ShellSettingsCache settings = loadShellSettings();
        List<UserRecord> users = discoverUsers(ctx);
        Set<String> oplusClonePkgs = discoverOplusClonePackages(ctx, settings);
        Map<String, String> cloneAliases = discoverCloneAliases(ctx, settings, oplusClonePkgs);

        if (!oplusClonePkgs.isEmpty() && !containsUser(users, 999)) {
            UserHandle h999 = userHandleOf(999);
            if (h999 != null) {
                users.add(new UserRecord(999, "MultiApp", h999));
            }
        }

        for (UserRecord u : users) {
            System.out.println("USER\t" + u.userId + "\t" + sanitizeSingleLine(u.name));
        }

        Map<String, ChooseOverride> chooseOverrides = loadOplusChooseOverrides();
        List<IconPackMeta> packs = discoverAllIconPacks(ctx, settings, chooseOverrides);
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

    // MARK: - 4. Render & Stream Authentic Home-Screen / Icon-Pack / ColorOS UXIcon / Badged Icons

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

        ShellSettingsCache settings = loadShellSettings();
        List<UserRecord> users = discoverUsers(ctx);
        Set<String> oplusClonePkgs = discoverOplusClonePackages(ctx, settings);
        Map<String, String> cloneAliases = discoverCloneAliases(ctx, settings, oplusClonePkgs);
        if (!oplusClonePkgs.isEmpty() && !containsUser(users, 999)) {
            UserHandle h999 = userHandleOf(999);
            if (h999 != null) {
                users.add(new UserRecord(999, "MultiApp", h999));
            }
        }

        Map<String, ChooseOverride> chooseOverrides = loadOplusChooseOverrides();
        List<IconPackMeta> packs = discoverAllIconPacks(ctx, settings, chooseOverrides);
        float colorOsCornerFraction = parseColorOsUxIconCornerFraction(settings);

        LoadedIconPack loadedPack = null;
        if (mode.startsWith("custom:")) {
            String targetPkg = mode.substring("custom:".length()).trim();
            if (!targetPkg.isEmpty()) {
                loadedPack = loadIconPack(ctx, targetPkg, findPackLabel(packs, targetPkg));
            }
        } else if ("auto".equals(mode)) {
            IconPackMeta active = null;
            for (IconPackMeta p : packs) {
                if (p.isActive) {
                    active = p;
                    break;
                }
            }
            // If ColorOS didn't write an explicit plaintext package key, still auto-apply
            // the installed third-party icon pack when one is present on the phone!
            if (active == null && !packs.isEmpty()) {
                active = packs.get(0);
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

        // Cache loaded packs for per-app `/data/oplus/uxicons/choose/<pkg>.cfg` overrides
        Map<String, Resources> packResCache = new HashMap<>();
        if (loadedPack != null) {
            packResCache.put(loadedPack.packageName, loadedPack.resources);
        }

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

        boolean skipTheme = "orig".equals(mode);

        for (AppRecord app : apps) {
            if (filterPkgs != null && !filterPkgs.contains(app.packageName)) {
                continue;
            }
            if (!includeSystem && app.isSystem && filterPkgs == null && app.userId == 0) {
                continue;
            }

            try {
                Bitmap rendered = renderAppIcon(
                        ctx, pm, app, loadedPack, chooseOverrides, packResCache,
                        backBmp, maskBmp, uponBmp, iconSize, skipTheme, colorOsCornerFraction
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
                // Skip individual bad drawable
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
            Map<String, ChooseOverride> chooseOverrides,
            Map<String, Resources> packResCache,
            Bitmap backBmp,
            Bitmap maskBmp,
            Bitmap uponBmp,
            int size,
            boolean skipTheme,
            float colorOsCornerFraction
    ) {
        UserHandle userHandle = userHandleOf(app.userId);
        Bitmap resultBitmap = null;
        boolean alreadyThemed = false;

        // Tier 1: ColorOS per-app manual desktop override (`/data/oplus/uxicons/choose/<pkg>.png` or `.cfg`)
        if (!skipTheme) {
            ChooseOverride ov = chooseOverrides.get(app.packageName);
            if (ov != null) {
                resultBitmap = loadChooseOverrideBitmap(pm, ov, packResCache, size);
                if (resultBitmap != null) {
                    alreadyThemed = true;
                }
            }
        }

        // Tier 2: Active Third-Party Icon Pack (`appfilter.xml` match -> renders PNG, WebP, VectorDrawable, AdaptiveIcon!)
        if (resultBitmap == null && !skipTheme && iconPack != null) {
            String drawableName = resolveIconPackDrawableName(iconPack, app.packageName, app.activityName);
            if (drawableName != null) {
                Drawable d = loadDrawableFromPack(iconPack, drawableName);
                if (d != null) {
                    resultBitmap = drawableToBitmap(d, size);
                    alreadyThemed = true;
                }
            }
        }

        // Tier 3: ColorOS ART+ / OEM Theme Engine filesystem cache (`/data/oplus/uxicons/<pkg>/` or `/data/theme/icons/`)
        if (resultBitmap == null && !skipTheme) {
            resultBitmap = loadColorOsUxOrThemeBitmap(app.packageName, size);
            if (resultBitmap != null) {
                alreadyThemed = true;
            }
        }

        // Tier 4: Android System Launcher / PackageManager icon (with icon pack mask if active)
        if (resultBitmap == null) {
            Drawable drawable = null;
            if (!skipTheme && app.launcherInfo != null) {
                try {
                    drawable = app.launcherInfo.getBadgedIcon(DisplayMetrics.DENSITY_XXHIGH);
                } catch (Throwable ignored) {}
                if (drawable == null) {
                    try {
                        drawable = app.launcherInfo.getIcon(DisplayMetrics.DENSITY_XXHIGH);
                    } catch (Throwable ignored) {}
                }
            }
            if (drawable == null && !skipTheme && app.activityName != null && !app.activityName.isEmpty()) {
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
            if (drawable == null && app.appInfo != null) {
                try {
                    drawable = skipTheme ? app.appInfo.loadUnbadgedIcon(pm) : pm.getApplicationIcon(app.appInfo);
                } catch (Throwable ignored) {}
            }
            if (drawable == null) {
                try {
                    drawable = pm.getApplicationIcon(app.packageName);
                } catch (Throwable ignored) {}
            }
            if (drawable == null) return null;

            if (!skipTheme && iconPack != null && (backBmp != null || maskBmp != null || uponBmp != null)) {
                resultBitmap = compositeWithIconPackMask(drawable, backBmp, maskBmp, uponBmp, iconPack.iconScale, size);
                alreadyThemed = true;
            } else {
                resultBitmap = drawableToBitmap(drawable, size);
            }
        }

        if (resultBitmap == null) return null;

        // Apply ColorOS desktop corner radius shape if configured and icon wasn't a custom transparent pack icon
        if (!skipTheme && colorOsCornerFraction > 0.0f && !alreadyThemed) {
            Bitmap shaped = applyRoundedClip(resultBitmap, colorOsCornerFraction);
            if (shaped != null) {
                resultBitmap.recycle();
                resultBitmap = shaped;
            }
        }

        // Badge cloned user icon (e.g. user 999) via PackageManager.getUserBadgedIcon when themed/custom
        if (app.userId != 0 && userHandle != null && (alreadyThemed || app.launcherInfo == null)) {
            try {
                Drawable badged = pm.getUserBadgedIcon(new BitmapDrawable(ctx.getResources(), resultBitmap), userHandle);
                if (badged != null) {
                    Bitmap badgedBmp = drawableToBitmap(badged, size);
                    if (badgedBmp != null) {
                        resultBitmap.recycle();
                        return badgedBmp;
                    }
                }
            } catch (Throwable ignored) {}
        }

        return resultBitmap;
    }

    // MARK: - 5. ColorOS `/data/oplus/uxicons/` & `key_ux_icon_config` Support

    private static Map<String, ChooseOverride> loadOplusChooseOverrides() {
        Map<String, ChooseOverride> map = new HashMap<>();
        File dir = new File(OPLUS_UX_CHOOSE_DIR);
        File[] files = dir.listFiles();
        if (files == null) return map;

        Map<String, File> pngMap = new HashMap<>();
        Map<String, File> cfgMap = new HashMap<>();
        for (File f : files) {
            if (!f.isFile()) continue;
            String name = f.getName();
            if (name.endsWith(".png")) {
                String pkg = name.substring(0, name.length() - 4);
                if (isValidPkg(pkg)) pngMap.put(pkg, f);
            } else if (name.endsWith(".cfg")) {
                String pkg = name.substring(0, name.length() - 4);
                if (isValidPkg(pkg)) cfgMap.put(pkg, f);
            }
        }

        Set<String> allPkgs = new HashSet<>(pngMap.keySet());
        allPkgs.addAll(cfgMap.keySet());
        for (String pkg : allPkgs) {
            String packPkg = "";
            String resName = "";
            File cfg = cfgMap.get(pkg);
            if (cfg != null) {
                try (FileInputStream fis = new FileInputStream(cfg)) {
                    Properties props = new Properties();
                    props.load(fis);
                    // ColorOS uses the spelling "chosse_icon_pack_name"
                    String p1 = props.getProperty("chosse_icon_pack_name");
                    if (p1 == null) p1 = props.getProperty("choose_icon_pack_name");
                    String r1 = props.getProperty("choose_drawable_res_name");
                    if (p1 != null) packPkg = p1.trim();
                    if (r1 != null) resName = r1.trim();
                } catch (Throwable ignored) {}
            }
            map.put(pkg, new ChooseOverride(packPkg, resName, pngMap.get(pkg)));
        }
        return map;
    }

    private static Bitmap loadChooseOverrideBitmap(
            PackageManager pm,
            ChooseOverride ov,
            Map<String, Resources> packResCache,
            int size
    ) {
        if (ov.pngFile != null && ov.pngFile.canRead()) {
            try {
                Bitmap decoded = BitmapFactory.decodeFile(ov.pngFile.getAbsolutePath());
                if (decoded != null) {
                    Bitmap scaled = Bitmap.createScaledBitmap(decoded, size, size, true);
                    if (scaled != decoded) decoded.recycle();
                    return scaled;
                }
            } catch (Throwable ignored) {}
        }
        if (isValidPkg(ov.iconPackPkg) && ov.drawableName != null && !ov.drawableName.isEmpty()) {
            try {
                Resources res = packResCache.get(ov.iconPackPkg);
                if (res == null) {
                    res = pm.getResourcesForApplication(ov.iconPackPkg);
                    packResCache.put(ov.iconPackPkg, res);
                }
                int id = res.getIdentifier(ov.drawableName, "drawable", ov.iconPackPkg);
                if (id == 0) id = res.getIdentifier(ov.drawableName, "mipmap", ov.iconPackPkg);
                if (id != 0) {
                    Drawable d = res.getDrawable(id, null);
                    if (d != null) return drawableToBitmap(d, size);
                }
            } catch (Throwable ignored) {}
        }
        return null;
    }

    private static Bitmap loadColorOsUxOrThemeBitmap(String pkg, int size) {
        // 1. ColorOS ART+ layered directory: /data/oplus/uxicons/<pkg>/recbg.png + recfg.png
        File pkgDir = new File(OPLUS_UX_BASE_DIR, pkg);
        if (pkgDir.isDirectory()) {
            File fgFile = new File(pkgDir, "recfg.png");
            File bgFile = new File(pkgDir, "recbg.png");
            if (fgFile.canRead() || bgFile.canRead()) {
                try {
                    Bitmap bg = bgFile.canRead() ? BitmapFactory.decodeFile(bgFile.getAbsolutePath()) : null;
                    Bitmap fg = fgFile.canRead() ? BitmapFactory.decodeFile(fgFile.getAbsolutePath()) : null;
                    if (bg != null || fg != null) {
                        Bitmap out = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888);
                        Canvas c = new Canvas(out);
                        Paint p = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.FILTER_BITMAP_FLAG);
                        Rect dst = new Rect(0, 0, size, size);
                        if (bg != null) {
                            c.drawBitmap(bg, null, dst, p);
                            bg.recycle();
                        }
                        if (fg != null) {
                            c.drawBitmap(fg, null, dst, p);
                            fg.recycle();
                        }
                        return out;
                    }
                } catch (Throwable ignored) {}
            }
        }

        // 2. OEM Theme Store icon directories: /data/theme/icons/<pkg>.png etc.
        for (String dirPath : OEM_THEME_ICON_DIRS) {
            File png = new File(dirPath, pkg + ".png");
            if (png.isFile() && png.canRead()) {
                try {
                    Bitmap decoded = BitmapFactory.decodeFile(png.getAbsolutePath());
                    if (decoded != null) {
                        Bitmap scaled = Bitmap.createScaledBitmap(decoded, size, size, true);
                        if (scaled != decoded) decoded.recycle();
                        return scaled;
                    }
                } catch (Throwable ignored) {}
            }
        }
        return null;
    }

    /**
     * Decodes ColorOS 64-bit packed `key_ux_icon_config`:
     * bits [59:48] hold radius (0..75 on a 150px box).
     */
    private static float parseColorOsUxIconCornerFraction(ShellSettingsCache settings) {
        String raw = settings.get("key_ux_icon_config");
        if (raw == null || raw.isEmpty()) return 0f;
        try {
            long cfg = Long.parseLong(raw.trim());
            if (cfg <= 0) return 0f;
            int rawRadius = (int) ((cfg >>> 48) & 0xFFFL);
            int radiusOn150 = rawRadius & 0xFF;
            if (radiusOn150 >= 75) return 0.50f;
            if (radiusOn150 >= 1) return Math.min(0.50f, radiusOn150 / 150.0f);
            return 0.22f;
        } catch (Throwable t) {
            return 0f;
        }
    }

    private static Bitmap applyRoundedClip(Bitmap src, float cornerFraction) {
        int w = src.getWidth();
        int h = src.getHeight();
        Bitmap out = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
        Canvas c = new Canvas(out);
        Path clip = new Path();
        float r = Math.min(w, h) * Math.max(0.04f, Math.min(0.50f, cornerFraction));
        clip.addRoundRect(new RectF(0, 0, w, h), r, r, Path.Direction.CW);
        c.clipPath(clip);
        c.drawBitmap(src, 0, 0, new Paint(Paint.ANTI_ALIAS_FLAG | Paint.FILTER_BITMAP_FLAG));
        return out;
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

    // MARK: - 6. Multi-User & ColorOS / OEM Clone Discovery + Real Custom Names

    private static List<UserRecord> discoverUsers(Context ctx) {
        Map<Integer, UserRecord> map = new LinkedHashMap<>();
        map.put(0, new UserRecord(0, "Owner", userHandleOf(0)));

        UserManager um = (UserManager) ctx.getSystemService(Context.USER_SERVICE);
        if (um != null) {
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

        // Also parse `pm list users` via shell for maximum compatibility
        String pmUsers = runSh("pm list users 2>/dev/null");
        if (pmUsers != null) {
            for (String line : pmUsers.split("\n")) {
                int idx = line.indexOf("UserInfo{");
                if (idx >= 0) {
                    String rest = line.substring(idx + 9);
                    String[] parts = rest.split(":");
                    if (parts.length >= 2) {
                        try {
                            int uid = Integer.parseInt(parts[0].trim());
                            if (uid >= 0 && !map.containsKey(uid)) {
                                map.put(uid, new UserRecord(uid, parts[1].trim(), userHandleOf(uid)));
                            }
                        } catch (Throwable ignored) {}
                    }
                }
            }
        }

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
            if (apps != null) {
                for (Object o : apps) {
                    if (o instanceof ApplicationInfo && (((ApplicationInfo) o).flags & ApplicationInfo.FLAG_SYSTEM) == 0) {
                        return true;
                    }
                }
            }
        } catch (Throwable ignored) {}
        return false;
    }

    private static Set<String> discoverOplusClonePackages(Context ctx, ShellSettingsCache settings) {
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
                for (Method m : cls.getMethods()) {
                    if (!m.getName().toLowerCase(Locale.ROOT).contains("multiapplist")) continue;
                    try {
                        Object listObj = null;
                        if (m.getParameterTypes().length == 0) {
                            listObj = m.invoke(mgr);
                        } else if (m.getParameterTypes().length == 1 && m.getParameterTypes()[0] == int.class) {
                            listObj = m.invoke(mgr, 0);
                        }
                        if (listObj instanceof List) {
                            for (Object item : (List<?>) listObj) {
                                if (item instanceof String && isValidPkg((String) item)) {
                                    pkgs.add((String) item);
                                }
                            }
                        }
                    } catch (Throwable ignored) {}
                }
            } catch (Throwable ignored) {}
        }

        for (Map.Entry<String, String> e : settings.allSettings.entrySet()) {
            String low = e.getKey().toLowerCase(Locale.ROOT);
            if (low.contains("clone_app_list") || low.contains("multi_app_list") || low.contains("oplus_multi_app")) {
                for (String token : e.getValue().split("[;,\\s\\[\\]\"'{}:]+")) {
                    if (isValidPkg(token)) pkgs.add(token);
                }
            }
        }
        return pkgs;
    }

    /**
     * Resolves user-configured custom names for cloned apps (e.g. ColorOS "微信 大号").
     */
    private static Map<String, String> discoverCloneAliases(
            Context ctx,
            ShellSettingsCache settings,
            Set<String> knownClonePkgs
    ) {
        Map<String, String> aliases = new HashMap<>();

        // 1. Dynamic reflection across all alias/config methods on OplusMultiAppManager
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

                // Inspect any no-arg method returning Map or Config object
                for (Method m : cls.getMethods()) {
                    String mLow = m.getName().toLowerCase(Locale.ROOT);
                    if (m.getParameterTypes().length == 0) {
                        if (Map.class.isAssignableFrom(m.getReturnType())) {
                            try {
                                Object res = m.invoke(mgr);
                                extractStringMap(res, aliases);
                            } catch (Throwable ignored) {}
                        } else if (mLow.contains("config")) {
                            try {
                                Object cfg = m.invoke(mgr);
                                if (cfg != null) extractAliasMapFromObject(cfg, aliases);
                            } catch (Throwable ignored) {}
                        }
                    }
                }

                for (String pkg : knownClonePkgs) {
                    String alias = invokeAnyMultiAppAliasMethod(cls, mgr, pkg);
                    if (alias != null && !alias.isEmpty() && !alias.equals(pkg)) {
                        aliases.put(pkg, alias);
                    }
                }
            } catch (Throwable ignored) {}
        }

        // 2. Scan shell-loaded Settings (system + secure + global) for any multiapp/clone rename keys
        for (Map.Entry<String, String> e : settings.allSettings.entrySet()) {
            String key = e.getKey();
            String val = e.getValue();
            String low = key.toLowerCase(Locale.ROOT);
            if (low.contains("multi_app") || low.contains("multiapp") || low.contains("clone")
                    || low.contains("dual") || low.contains("parallel")) {
                if (low.contains("rename") || low.contains("alias") || low.contains("name") || low.contains("label")) {
                    String pkgInKey = extractAnyPkgFromText(key);
                    if (pkgInKey != null && !isValidPkg(val) && !"0".equals(val) && !"1".equals(val)) {
                        aliases.put(pkgInKey, val);
                    } else {
                        parseKeyValueAliases(val, aliases);
                    }
                } else if (val.contains("=") || val.contains(":")) {
                    parseKeyValueAliases(val, aliases);
                }
            }
        }

        // 3. Also inspect dumpsys oplus_multi_app / dumpsys multiapp / content provider via shell
        String dump = runSh("dumpsys oplus_multi_app 2>/dev/null; dumpsys oplus_multiapp 2>/dev/null; dumpsys multiapp 2>/dev/null; content query --uri content://com.oplus.multiapp.provider/multiapp 2>/dev/null");
        if (dump != null && !dump.isEmpty()) {
            parseKeyValueAliases(dump, aliases);
        }

        return aliases;
    }

    private static String invokeAnyMultiAppAliasMethod(Class<?> cls, Object mgr, String pkg) {
        for (Method m : cls.getMethods()) {
            String name = m.getName().toLowerCase(Locale.ROOT);
            if (!name.contains("alias") && !name.contains("label") && !name.contains("rename")) continue;
            if (m.getReturnType() != String.class && m.getReturnType() != CharSequence.class) continue;
            Class<?>[] params = m.getParameterTypes();
            try {
                Object res = null;
                if (params.length == 1 && params[0] == String.class) {
                    res = m.invoke(mgr, pkg);
                } else if (params.length == 2 && params[0] == String.class && params[1] == int.class) {
                    res = m.invoke(mgr, pkg, 999);
                } else if (params.length == 2 && params[0] == int.class && params[1] == String.class) {
                    res = m.invoke(mgr, 999, pkg);
                }
                if (res != null) {
                    String s = res.toString().trim();
                    if (!s.isEmpty() && !s.equals(pkg)) return s;
                }
            } catch (Throwable ignored) {}
        }
        return null;
    }

    private static void extractStringMap(Object obj, Map<String, String> out) {
        if (!(obj instanceof Map)) return;
        for (Map.Entry<?, ?> e : ((Map<?, ?>) obj).entrySet()) {
            if (e.getKey() instanceof String && e.getValue() instanceof String) {
                String k = ((String) e.getKey()).trim();
                String v = ((String) e.getValue()).trim();
                if (isValidPkg(k) && !v.isEmpty() && !isValidPkg(v)) {
                    out.put(k, v);
                }
            }
        }
    }

    private static void extractAliasMapFromObject(Object obj, Map<String, String> out) {
        for (Method m : obj.getClass().getMethods()) {
            if (m.getParameterTypes().length == 0 && Map.class.isAssignableFrom(m.getReturnType())) {
                try {
                    extractStringMap(m.invoke(obj), out);
                } catch (Throwable ignored) {}
            }
        }
        for (Field f : obj.getClass().getDeclaredFields()) {
            if (Map.class.isAssignableFrom(f.getType())) {
                try {
                    f.setAccessible(true);
                    extractStringMap(f.get(obj), out);
                } catch (Throwable ignored) {}
            }
        }
    }

    private static void parseKeyValueAliases(String raw, Map<String, String> out) {
        if (raw == null || raw.isEmpty()) return;
        for (String line : raw.split("\n")) {
            String trimmed = line.trim();
            int lb = trimmed.indexOf('{');
            int rb = trimmed.lastIndexOf('}');
            String body = (lb >= 0 && rb > lb) ? trimmed.substring(lb + 1, rb) : trimmed;
            for (String part : body.split("[,;]+")) {
                String clean = part.trim().replace("\"", "");
                int sep = clean.indexOf('=');
                if (sep < 0) sep = clean.indexOf(':');
                if (sep > 0) {
                    String k = clean.substring(0, sep).trim();
                    String v = clean.substring(sep + 1).trim();
                    if (isValidPkg(k) && !v.isEmpty() && !"null".equalsIgnoreCase(v) && !isValidPkg(v)) {
                        out.put(k, v);
                    }
                }
            }
        }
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

    // MARK: - 7. App Collection Across All Users (with `pm.getUserBadgedLabel`!)

    private static List<AppRecord> collectApps(
            Context ctx,
            List<UserRecord> users,
            Map<String, String> cloneAliases,
            Set<String> oplusClonePkgs,
            boolean thirdPartyOnly
    ) {
        PackageManager pm = ctx.getPackageManager();
        LauncherApps launcherApps = (LauncherApps) ctx.getSystemService(Context.LAUNCHER_APPS_SERVICE);

        Map<String, AppRecord> primaryByPkg = new LinkedHashMap<>();
        List<AppRecord> allApps = new ArrayList<>();

        for (UserRecord user : users) {
            Map<String, AppRecord> perUser = new LinkedHashMap<>();

            // Method A: LauncherApps.getActivityList(null, userHandle)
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
                                alias = resolveCloneAlias(pm, user.handle, pkg, label, primaryByPkg.get(pkg), cloneAliases);
                            }

                            perUser.put(pkg, new AppRecord(user.userId, pkg, isSys, act, label, alias, info, ai));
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

            // Method C: For cloned users (user 999, 10, etc.), supplement via getInstalledApplicationsAsUser
            // + `pm list packages --user <uid>` + Oplus clone list
            if (user.userId != 0) {
                Set<String> extraClonePkgs = new LinkedHashSet<>();
                if (user.userId == 999) {
                    extraClonePkgs.addAll(oplusClonePkgs);
                    extraClonePkgs.addAll(cloneAliases.keySet());
                }
                try {
                    Method m = pm.getClass().getMethod("getInstalledApplicationsAsUser", int.class, int.class);
                    List<?> installed = (List<?>) m.invoke(pm, 0, user.userId);
                    if (installed != null) {
                        for (Object o : installed) {
                            if (o instanceof ApplicationInfo) {
                                ApplicationInfo ai = (ApplicationInfo) o;
                                boolean isSys = (ai.flags & ApplicationInfo.FLAG_SYSTEM) != 0;
                                if (!isSys && primaryByPkg.containsKey(ai.packageName)) {
                                    extraClonePkgs.add(ai.packageName);
                                }
                            }
                        }
                    }
                } catch (Throwable ignored) {}

                String pmUserPkgs = runSh("pm list packages --user " + user.userId + " 2>/dev/null");
                if (pmUserPkgs != null) {
                    for (String line : pmUserPkgs.split("\n")) {
                        String trimmed = line.trim();
                        if (trimmed.startsWith("package:")) {
                            String p = trimmed.substring(8).trim();
                            if (primaryByPkg.containsKey(p) && !primaryByPkg.get(p).isSystem) {
                                extraClonePkgs.add(p);
                            }
                        }
                    }
                }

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
                    String alias = resolveCloneAlias(pm, user.handle, pkg, baseLabel, primary, cloneAliases);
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
            PackageManager pm,
            UserHandle userHandle,
            String pkg,
            String launcherLabel,
            AppRecord primary,
            Map<String, String> cloneAliases
    ) {
        String primaryLabel = primary != null ? primary.label : "";

        // Priority 1: Explicit alias from OplusMultiAppManager / Settings / dumpsys
        String known = cloneAliases.get(pkg);
        if (known != null && !known.isEmpty()) return known;

        // Priority 2: On-demand OplusMultiAppManager reflection for this specific package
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
                    String a = invokeAnyMultiAppAliasMethod(cls, mgr, pkg);
                    if (a != null && !a.isEmpty() && !a.equals(pkg)) {
                        cloneAliases.put(pkg, a);
                        return a;
                    }
                }
            } catch (Throwable ignored) {}
        }

        // Priority 3: Official Android API `PackageManager.getUserBadgedLabel(baseLabel, userHandle)`!
        // On ColorOS/OnePlus/MIUI/Samsung, OEM ApplicationPackageManager overrides this method
        // to return the user's custom cloned app label (e.g. "微信 大号").
        if (userHandle != null) {
            String baseForBadge = !primaryLabel.isEmpty() ? primaryLabel : launcherLabel;
            if (baseForBadge != null && !baseForBadge.isEmpty()) {
                try {
                    CharSequence badged = pm.getUserBadgedLabel(baseForBadge, userHandle);
                    String badgedStr = safeStr(badged);
                    if (!badgedStr.isEmpty() && !badgedStr.equals(baseForBadge) && !badgedStr.equals(pkg)) {
                        cloneAliases.put(pkg, badgedStr);
                        return badgedStr;
                    }
                } catch (Throwable ignored) {}
            }
        }

        // Priority 4: LauncherApps returned a distinct label vs primary user
        if (launcherLabel != null && !launcherLabel.isEmpty() && !primaryLabel.isEmpty()
                && !launcherLabel.equals(primaryLabel)) {
            return launcherLabel;
        }
        return "";
    }

    // MARK: - 8. Comprehensive Icon Pack Discovery (Intent Filters + Full `appfilter` Scan!)

    private static List<IconPackMeta> discoverAllIconPacks(
            Context ctx,
            ShellSettingsCache settings,
            Map<String, ChooseOverride> chooseOverrides
    ) {
        PackageManager pm = ctx.getPackageManager();
        Map<String, IconPackMeta> found = new LinkedHashMap<>();

        // Method 1: Standard launcher theme intent filters
        for (String action : ICON_PACK_ACTIONS) {
            try {
                Intent intent = new Intent(action);
                List<ResolveInfo> list = pm.queryIntentActivities(intent, 0);
                if (list == null) continue;
                for (ResolveInfo ri : list) {
                    if (ri.activityInfo == null || ri.activityInfo.packageName == null) continue;
                    addIconPackCandidate(pm, found, ri.activityInfo.packageName);
                }
            } catch (Throwable ignored) {}
        }

        // Method 2 (Critical for ColorOS / CoolApk / IconPackStudio packs!):
        // Scan ALL installed third-party packages for `res/xml/appfilter` or `assets/appfilter.xml`,
        // matching `opIconChanger/IconPackParser.kt` so packs without ADW intent filters are never missed!
        try {
            List<ApplicationInfo> installed = pm.getInstalledApplications(0);
            if (installed != null) {
                for (ApplicationInfo ai : installed) {
                    if (ai == null || ai.packageName == null) continue;
                    if ((ai.flags & ApplicationInfo.FLAG_SYSTEM) != 0) continue;
                    if (found.containsKey(ai.packageName)) continue;
                    if (packageContainsAppFilter(pm, ai.packageName)) {
                        addIconPackCandidate(pm, found, ai.packageName);
                    }
                }
            }
        } catch (Throwable ignored) {}

        // Method 3: Any pack referenced in `/data/oplus/uxicons/choose/*.cfg`
        Map<String, Integer> choosePackCounts = new HashMap<>();
        for (ChooseOverride ov : chooseOverrides.values()) {
            if (isValidPkg(ov.iconPackPkg)) {
                addIconPackCandidate(pm, found, ov.iconPackPkg);
                choosePackCounts.put(ov.iconPackPkg, choosePackCounts.getOrDefault(ov.iconPackPkg, 0) + 1);
            }
        }

        // Detect which pack is currently active on the desktop
        String activePkg = detectActiveIconPackPackage(pm, settings, found.keySet(), choosePackCounts);
        if (activePkg != null && !activePkg.isEmpty()) {
            addIconPackCandidate(pm, found, activePkg);
            IconPackMeta meta = found.get(activePkg);
            if (meta != null) meta.isActive = true;
        }

        // Sort: active pack first, then most recently installed/updated pack first
        List<IconPackMeta> list = new ArrayList<>(found.values());
        Collections.sort(list, (a, b) -> {
            if (a.isActive != b.isActive) return a.isActive ? -1 : 1;
            long ta = getLastUpdateTime(pm, a.packageName);
            long tb = getLastUpdateTime(pm, b.packageName);
            return Long.compare(tb, ta);
        });
        return list;
    }

    private static void addIconPackCandidate(PackageManager pm, Map<String, IconPackMeta> found, String pkg) {
        if (!isValidPkg(pkg) || found.containsKey(pkg)) return;
        try {
            ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
            String label = safeStr(pm.getApplicationLabel(ai));
            found.put(pkg, new IconPackMeta(pkg, label.isEmpty() ? pkg : label, false));
        } catch (Throwable ignored) {}
    }

    private static boolean packageContainsAppFilter(PackageManager pm, String pkg) {
        try {
            Resources res = pm.getResourcesForApplication(pkg);
            if (res.getIdentifier("appfilter", "xml", pkg) != 0) {
                return true;
            }
            String[] rootAssets = res.getAssets().list("");
            if (rootAssets != null) {
                for (String name : rootAssets) {
                    if ("appfilter.xml".equalsIgnoreCase(name)) {
                        return true;
                    }
                }
            }
        } catch (Throwable ignored) {}
        return false;
    }

    private static String detectActiveIconPackPackage(
            PackageManager pm,
            ShellSettingsCache settings,
            Set<String> knownPackPackages,
            Map<String, Integer> choosePackCounts
    ) {
        // 1. Check all Settings (system + secure + global) for any icon/theme/ux key referencing a discovered pack
        for (Map.Entry<String, String> e : settings.allSettings.entrySet()) {
            String lowKey = e.getKey().toLowerCase(Locale.ROOT);
            String val = e.getValue();
            if (!(lowKey.contains("icon") || lowKey.contains("uxicon") || lowKey.contains("theme"))) continue;

            for (String packPkg : knownPackPackages) {
                if (val.contains(packPkg)) {
                    return packPkg;
                }
            }
            if (lowKey.contains("icon_pack") || lowKey.contains("iconpack") || lowKey.contains("ux_icon_theme")) {
                for (String token : val.split("[^a-zA-Z0-9._]+")) {
                    if (isValidPkg(token) && !token.startsWith("android.") && !token.startsWith("com.android.")
                            && !token.startsWith("com.oplus.") && isPackageInstalled(pm, token)) {
                        return token;
                    }
                }
            }
        }

        // 2. Most frequently referenced pack in `/data/oplus/uxicons/choose/*.cfg`
        String topChoosePack = null;
        int topCount = 0;
        for (Map.Entry<String, Integer> e : choosePackCounts.entrySet()) {
            if (e.getValue() > topCount) {
                topCount = e.getValue();
                topChoosePack = e.getKey();
            }
        }
        return topChoosePack;
    }

    private static long getLastUpdateTime(PackageManager pm, String pkg) {
        try {
            PackageInfo pi = pm.getPackageInfo(pkg, 0);
            return pi.lastUpdateTime;
        } catch (Throwable t) {
            return 0L;
        }
    }

    private static boolean isPackageInstalled(PackageManager pm, String pkg) {
        try {
            pm.getPackageInfo(pkg, 0);
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    // MARK: - 9. Android-Native `appfilter.xml` Loader

    private static LoadedIconPack loadIconPack(Context ctx, String packPkg, String displayName) {
        try {
            PackageManager pm = ctx.getPackageManager();
            Resources res = pm.getResourcesForApplication(packPkg);
            LoadedIconPack pack = new LoadedIconPack(packPkg, displayName != null ? displayName : packPkg, res);

            int xmlId = res.getIdentifier("appfilter", "xml", packPkg);
            if (xmlId != 0) {
                XmlResourceParser xrp = res.getXml(xmlId);
                try {
                    parseAppFilter(xrp, pack);
                } finally {
                    xrp.close();
                }
            }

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

    // MARK: - 10. Reflection & Utility Helpers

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
            String s = uh.toString();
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
