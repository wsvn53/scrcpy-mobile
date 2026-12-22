package com.scrcpy.remote.companion;

import android.annotation.SuppressLint;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ActivityInfo;
import android.content.pm.ApplicationInfo;
import android.content.pm.LauncherActivityInfo;
import android.content.pm.LauncherApps;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.content.res.Resources;
import android.os.UserHandle;
import android.os.UserManager;
import android.provider.Settings;
import android.util.Base64;

import java.io.File;
import java.io.FileInputStream;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Properties;
import java.util.Set;

/**
 * Modular Android-side app, multi-user clone, custom clone alias, and icon pack scanner.
 * Designed to be copied directly into the future `scrcpy-android-cam` receiver app without changes.
 *
 * Because this runs inside a real Android Application context (with QUERY_ALL_PACKAGES & real
 * system theme Configuration), `LauncherApps.getActivityList(null, userHandle)` and
 * `PackageManager.getUserBadgedLabel/Icon` automatically return authentic OEM launcher labels
 * (including ColorOS cloned app custom names like "微信 大号") and home-screen themed icons!
 */
@SuppressLint("PrivateApi,DiscouragedPrivateApi,SoonBlockedPrivateApi")
public final class CompanionAppScanner {

    public static final String OPLUS_UX_CHOOSE_DIR = "/data/oplus/uxicons/choose";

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

    public static final class UserRecord {
        public final int userId;
        public final String name;
        public final UserHandle handle;

        public UserRecord(int userId, String name, UserHandle handle) {
            this.userId = userId;
            this.name = name != null ? name : "";
            this.handle = handle;
        }
    }

    public static final class AppRecord {
        public final int userId;
        public final String packageName;
        public final boolean isSystem;
        public final String activityName;
        public final String label;
        public final String customAlias;
        public final LauncherActivityInfo launcherInfo;
        public final ApplicationInfo appInfo;

        public AppRecord(int userId, String packageName, boolean isSystem, String activityName,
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

    public static final class IconPackMeta {
        public final String packageName;
        public final String displayName;
        public boolean isActive;

        public IconPackMeta(String packageName, String displayName, boolean isActive) {
            this.packageName = packageName;
            this.displayName = displayName;
            this.isActive = isActive;
        }
    }

    public static final class ChooseOverride {
        public final String iconPackPkg;
        public final String drawableName;
        public final File pngFile;

        public ChooseOverride(String iconPackPkg, String drawableName, File pngFile) {
            this.iconPackPkg = iconPackPkg;
            this.drawableName = drawableName;
            this.pngFile = pngFile;
        }
    }

    public static final class ScanSnapshot {
        public final List<UserRecord> users;
        public final List<IconPackMeta> iconPacks;
        public final Map<String, ChooseOverride> chooseOverrides;
        public final List<AppRecord> apps;

        public ScanSnapshot(List<UserRecord> users, List<IconPackMeta> iconPacks,
                            Map<String, ChooseOverride> chooseOverrides, List<AppRecord> apps) {
            this.users = users;
            this.iconPacks = iconPacks;
            this.chooseOverrides = chooseOverrides;
            this.apps = apps;
        }
    }

    public static ScanSnapshot scanAll(Context ctx, Set<String> extraClonePackagesFromHost) {
        List<UserRecord> users = discoverUsers(ctx);
        Set<String> oplusClones = discoverOplusClonePackages(ctx);
        if (extraClonePackagesFromHost != null) {
            oplusClones.addAll(extraClonePackagesFromHost);
        }

        if (!oplusClones.isEmpty() && !containsUser(users, 999)) {
            UserHandle h999 = userHandleOf(999);
            if (h999 != null) {
                users.add(new UserRecord(999, "MultiApp", h999));
            }
        }

        Map<String, String> cloneAliases = discoverCloneAliases(ctx, oplusClones);
        Map<String, ChooseOverride> chooseOverrides = loadOplusChooseOverrides();
        List<IconPackMeta> iconPacks = discoverAllIconPacks(ctx, chooseOverrides);
        List<AppRecord> apps = collectApps(ctx, users, cloneAliases, oplusClones);

        return new ScanSnapshot(users, iconPacks, chooseOverrides, apps);
    }

    public static List<UserRecord> discoverUsers(Context ctx) {
        Map<Integer, UserRecord> map = new LinkedHashMap<>();
        map.put(0, new UserRecord(0, "Owner", userHandleOf(0)));

        UserManager um = (UserManager) ctx.getSystemService(Context.USER_SERVICE);
        if (um != null) {
            try {
                // In a real Application context, UserManager.getUserProfiles() reliably returns
                // both primary user 0 AND associated ColorOS/MIUI clone profile (999) / work profile (10)!
                List<UserHandle> profiles = um.getUserProfiles();
                if (profiles != null) {
                    for (UserHandle uh : profiles) {
                        int uid = extractUserId(uh);
                        if (uid >= 0 && !map.containsKey(uid)) {
                            String name = (uid == 999) ? "MultiApp" : (uid == 998 ? "Clone 2" : "U" + uid);
                            map.put(uid, new UserRecord(uid, name, uh));
                        }
                    }
                }
            } catch (Throwable ignored) {}

            // Best-effort hidden getUsers()
            try {
                Method m = um.getClass().getMethod("getUsers");
                Object list = m.invoke(um);
                if (list instanceof List) {
                    for (Object ui : (List<?>) list) {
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

        // Also check LauncherApps.getProfiles() (Android 8+)
        LauncherApps la = (LauncherApps) ctx.getSystemService(Context.LAUNCHER_APPS_SERVICE);
        if (la != null) {
            try {
                List<UserHandle> profiles = la.getProfiles();
                if (profiles != null) {
                    for (UserHandle uh : profiles) {
                        int uid = extractUserId(uh);
                        if (uid >= 0 && !map.containsKey(uid)) {
                            String name = (uid == 999) ? "MultiApp" : (uid == 998 ? "Clone 2" : "U" + uid);
                            map.put(uid, new UserRecord(uid, name, uh));
                        }
                    }
                }
            } catch (Throwable ignored) {}
        }

        List<UserRecord> result = new ArrayList<>(map.values());
        Collections.sort(result, (a, b) -> Integer.compare(a.userId, b.userId));
        return result;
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

        String[] settingKeys = new String[]{"clone_app_list", "multi_app_list", "oplus_multi_app_list"};
        for (String k : settingKeys) {
            String val = readSetting(ctx, k);
            if (val != null) {
                for (String token : val.split("[;,\\s\\[\\]\"'{}:]+")) {
                    if (isValidPkg(token)) pkgs.add(token);
                }
            }
        }
        return pkgs;
    }

    private static Map<String, String> discoverCloneAliases(Context ctx, Set<String> clonePkgs) {
        Map<String, String> aliases = new HashMap<>();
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
                    if (m.getParameterTypes().length == 0) {
                        if (Map.class.isAssignableFrom(m.getReturnType())) {
                            try {
                                extractStringMap(m.invoke(mgr), aliases);
                            } catch (Throwable ignored) {}
                        } else if (m.getName().toLowerCase(Locale.ROOT).contains("config")) {
                            try {
                                Object cfg = m.invoke(mgr);
                                if (cfg != null) extractAliasMapFromObject(cfg, aliases);
                            } catch (Throwable ignored) {}
                        }
                    }
                }

                for (String pkg : clonePkgs) {
                    String a = invokeAnyAliasMethod(cls, mgr, pkg);
                    if (a != null && !a.isEmpty() && !a.equals(pkg)) {
                        aliases.put(pkg, a);
                    }
                }
            } catch (Throwable ignored) {}
        }
        return aliases;
    }

    private static List<AppRecord> collectApps(
            Context ctx,
            List<UserRecord> users,
            Map<String, String> cloneAliases,
            Set<String> oplusClonePkgs
    ) {
        PackageManager pm = ctx.getPackageManager();
        LauncherApps launcherApps = (LauncherApps) ctx.getSystemService(Context.LAUNCHER_APPS_SERVICE);

        Map<String, AppRecord> primaryByPkg = new LinkedHashMap<>();
        List<AppRecord> allApps = new ArrayList<>();

        for (UserRecord user : users) {
            Map<String, AppRecord> perUser = new LinkedHashMap<>();

            // Primary source: Android official `LauncherApps.getActivityList(null, userHandle)`!
            // Inside a real Application context, this returns the exact apps, labels (including
            // ColorOS custom clone names!), and badged icons that the system Launcher displays.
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

            // Fallback for primary user via PackageManager.queryIntentActivities
            if (user.userId == 0 && perUser.isEmpty()) {
                Intent mainIntent = new Intent(Intent.ACTION_MAIN, null);
                mainIntent.addCategory(Intent.CATEGORY_LAUNCHER);
                List<ResolveInfo> resolved = pm.queryIntentActivities(mainIntent, PackageManager.MATCH_ALL);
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

            // Supplement cloned user 999 with host-supplied / Oplus-discovered clone packages
            if (user.userId != 0) {
                Set<String> extraPkgs = new LinkedHashSet<>();
                if (user.userId == 999) {
                    extraPkgs.addAll(oplusClonePkgs);
                    extraPkgs.addAll(cloneAliases.keySet());
                }
                for (String pkg : extraPkgs) {
                    if (perUser.containsKey(pkg)) continue;
                    AppRecord primary = primaryByPkg.get(pkg);
                    ApplicationInfo ai = primary != null ? primary.appInfo : null;
                    if (ai == null) {
                        try { ai = pm.getApplicationInfo(pkg, 0); } catch (Throwable ignored) {}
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

        // 1. LauncherApps.getLabel() inside real Application context ALREADY reflects ColorOS
        //    custom cloned app names when it differs from primary user!
        if (launcherLabel != null && !launcherLabel.isEmpty() && !primaryLabel.isEmpty()
                && !launcherLabel.equals(primaryLabel)) {
            return launcherLabel;
        }

        // 2. Explicit alias from OplusMultiAppManager
        String known = cloneAliases.get(pkg);
        if (known != null && !known.isEmpty()) return known;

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
                    String a = invokeAnyAliasMethod(cls, mgr, pkg);
                    if (a != null && !a.isEmpty() && !a.equals(pkg)) {
                        cloneAliases.put(pkg, a);
                        return a;
                    }
                }
            } catch (Throwable ignored) {}
        }

        // 3. Official Android API: PackageManager.getUserBadgedLabel(baseLabel, userHandle)
        if (userHandle != null) {
            String base = !primaryLabel.isEmpty() ? primaryLabel : launcherLabel;
            if (base != null && !base.isEmpty()) {
                try {
                    String badged = safeStr(pm.getUserBadgedLabel(base, userHandle));
                    if (!badged.isEmpty() && !badged.equals(base) && !badged.equals(pkg)) {
                        cloneAliases.put(pkg, badged);
                        return badged;
                    }
                } catch (Throwable ignored) {}
            }
        }
        return "";
    }

    public static Map<String, ChooseOverride> loadOplusChooseOverrides() {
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

        Set<String> allPkgs = new LinkedHashSet<>(pngMap.keySet());
        allPkgs.addAll(cfgMap.keySet());
        for (String pkg : allPkgs) {
            String packPkg = "";
            String resName = "";
            File cfg = cfgMap.get(pkg);
            if (cfg != null) {
                try (FileInputStream fis = new FileInputStream(cfg)) {
                    Properties props = new Properties();
                    props.load(fis);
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

    public static List<IconPackMeta> discoverAllIconPacks(Context ctx, Map<String, ChooseOverride> chooseOverrides) {
        PackageManager pm = ctx.getPackageManager();
        Map<String, IconPackMeta> found = new LinkedHashMap<>();

        // 1. Standard theme intents
        for (String action : ICON_PACK_ACTIONS) {
            try {
                List<ResolveInfo> list = pm.queryIntentActivities(new Intent(action), PackageManager.MATCH_ALL);
                if (list == null) continue;
                for (ResolveInfo ri : list) {
                    if (ri.activityInfo != null && ri.activityInfo.packageName != null) {
                        addPackCandidate(pm, found, ri.activityInfo.packageName);
                    }
                }
            } catch (Throwable ignored) {}
        }

        // 2. Full appfilter scan across all installed third-party packages (catches CoolApk / ColorOS packs!)
        try {
            List<ApplicationInfo> installed = pm.getInstalledApplications(PackageManager.MATCH_ALL);
            if (installed != null) {
                for (ApplicationInfo ai : installed) {
                    if (ai == null || ai.packageName == null) continue;
                    if ((ai.flags & ApplicationInfo.FLAG_SYSTEM) != 0) continue;
                    if (found.containsKey(ai.packageName)) continue;
                    if (hasAppFilter(pm, ai.packageName)) {
                        addPackCandidate(pm, found, ai.packageName);
                    }
                }
            }
        } catch (Throwable ignored) {}

        // 3. Packs referenced in /data/oplus/uxicons/choose/*.cfg
        Map<String, Integer> chooseCounts = new HashMap<>();
        for (ChooseOverride ov : chooseOverrides.values()) {
            if (isValidPkg(ov.iconPackPkg)) {
                addPackCandidate(pm, found, ov.iconPackPkg);
                chooseCounts.put(ov.iconPackPkg, chooseCounts.getOrDefault(ov.iconPackPkg, 0) + 1);
            }
        }

        // Detect active pack from Settings or choose/*.cfg
        String activePkg = detectActiveIconPack(ctx, found.keySet(), chooseCounts);
        if (activePkg != null && !activePkg.isEmpty()) {
            addPackCandidate(pm, found, activePkg);
            IconPackMeta meta = found.get(activePkg);
            if (meta != null) meta.isActive = true;
        }

        List<IconPackMeta> result = new ArrayList<>(found.values());
        Collections.sort(result, (a, b) -> {
            if (a.isActive != b.isActive) return a.isActive ? -1 : 1;
            return Long.compare(getLastUpdateTime(pm, b.packageName), getLastUpdateTime(pm, a.packageName));
        });
        return result;
    }

    private static String detectActiveIconPack(Context ctx, Set<String> knownPacks, Map<String, Integer> chooseCounts) {
        String[] keys = new String[]{
                "key_ux_icon_theme_package",
                "oplus_ux_icon_pack_package",
                "icon_pack_package",
                "icon_pack_pkg",
                "launcher_icon_pack",
                "pref_icon_pack"
        };
        for (String key : keys) {
            String val = readSetting(ctx, key);
            if (val == null || val.isEmpty()) continue;
            for (String p : knownPacks) {
                if (val.contains(p)) return p;
            }
        }
        String best = null;
        int bestCount = 0;
        for (Map.Entry<String, Integer> e : chooseCounts.entrySet()) {
            if (e.getValue() > bestCount) {
                bestCount = e.getValue();
                best = e.getKey();
            }
        }
        return best;
    }

    private static void addPackCandidate(PackageManager pm, Map<String, IconPackMeta> found, String pkg) {
        if (!isValidPkg(pkg) || found.containsKey(pkg)) return;
        try {
            ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
            String label = safeStr(pm.getApplicationLabel(ai));
            found.put(pkg, new IconPackMeta(pkg, label.isEmpty() ? pkg : label, false));
        } catch (Throwable ignored) {}
    }

    private static boolean hasAppFilter(PackageManager pm, String pkg) {
        try {
            Resources res = pm.getResourcesForApplication(pkg);
            if (res.getIdentifier("appfilter", "xml", pkg) != 0) return true;
            String[] assets = res.getAssets().list("");
            if (assets != null) {
                for (String a : assets) {
                    if ("appfilter.xml".equalsIgnoreCase(a)) return true;
                }
            }
        } catch (Throwable ignored) {}
        return false;
    }

    private static String invokeAnyAliasMethod(Class<?> cls, Object mgr, String pkg) {
        for (Method m : cls.getMethods()) {
            String name = m.getName().toLowerCase(Locale.ROOT);
            if (!name.contains("alias") && !name.contains("label") && !name.contains("rename")) continue;
            if (m.getReturnType() != String.class && m.getReturnType() != CharSequence.class) continue;
            Class<?>[] p = m.getParameterTypes();
            try {
                Object res = null;
                if (p.length == 1 && p[0] == String.class) res = m.invoke(mgr, pkg);
                else if (p.length == 2 && p[0] == String.class && p[1] == int.class) res = m.invoke(mgr, pkg, 999);
                else if (p.length == 2 && p[0] == int.class && p[1] == String.class) res = m.invoke(mgr, 999, pkg);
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
                if (isValidPkg(k) && !v.isEmpty() && !isValidPkg(v)) out.put(k, v);
            }
        }
    }

    private static void extractAliasMapFromObject(Object obj, Map<String, String> out) {
        for (Method m : obj.getClass().getMethods()) {
            if (m.getParameterTypes().length == 0 && Map.class.isAssignableFrom(m.getReturnType())) {
                try { extractStringMap(m.invoke(obj), out); } catch (Throwable ignored) {}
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

    public static String readSetting(Context ctx, String key) {
        try {
            String s = Settings.System.getString(ctx.getContentResolver(), key);
            if (s != null && !s.isEmpty()) return s;
        } catch (Throwable ignored) {}
        try {
            String s = Settings.Secure.getString(ctx.getContentResolver(), key);
            if (s != null && !s.isEmpty()) return s;
        } catch (Throwable ignored) {}
        try {
            String s = Settings.Global.getString(ctx.getContentResolver(), key);
            if (s != null && !s.isEmpty()) return s;
        } catch (Throwable ignored) {}
        return null;
    }

    public static UserHandle userHandleOf(int userId) {
        try {
            return (UserHandle) UserHandle.class.getMethod("of", int.class).invoke(null, userId);
        } catch (Throwable ignored) {}
        try {
            Constructor<UserHandle> ctor = UserHandle.class.getDeclaredConstructor(int.class);
            ctor.setAccessible(true);
            return ctor.newInstance(userId);
        } catch (Throwable ignored) {}
        return null;
    }

    public static int extractUserId(UserHandle uh) {
        if (uh == null) return -1;
        try {
            return (Integer) UserHandle.class.getMethod("getIdentifier").invoke(uh);
        } catch (Throwable ignored) {}
        try {
            String s = uh.toString();
            int l = s.indexOf('{');
            int r = s.indexOf('}');
            if (l >= 0 && r > l) return Integer.parseInt(s.substring(l + 1, r));
        } catch (Throwable ignored) {}
        return -1;
    }

    private static boolean containsUser(List<UserRecord> users, int uid) {
        for (UserRecord u : users) if (u.userId == uid) return true;
        return false;
    }

    private static long getLastUpdateTime(PackageManager pm, String pkg) {
        try {
            PackageInfo pi = pm.getPackageInfo(pkg, 0);
            return pi.lastUpdateTime;
        } catch (Throwable t) {
            return 0L;
        }
    }

    private static int getIntField(Object obj, String name, int def) {
        try { return obj.getClass().getField(name).getInt(obj); } catch (Throwable t) { return def; }
    }

    private static String getStringField(Object obj, String name, String def) {
        try {
            Object v = obj.getClass().getField(name).get(obj);
            return v != null ? v.toString() : def;
        } catch (Throwable t) { return def; }
    }

    public static boolean isValidPkg(String s) {
        if (s == null || s.length() < 3 || !s.contains(".") || s.contains(" ")) return false;
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            boolean ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
                    || (c >= '0' && c <= '9') || c == '.' || c == '_';
            if (!ok) return false;
        }
        return true;
    }

    public static String safeStr(CharSequence cs) {
        return cs == null ? "" : cs.toString().trim();
    }

    public static String sanitizeSingleLine(String s) {
        if (s == null) return "";
        return s.replace('\t', ' ').replace('\n', ' ').replace('\r', ' ').trim();
    }

    public static String b64(String s) {
        if (s == null || s.isEmpty()) return "";
        return Base64.encodeToString(s.getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP);
    }
}
