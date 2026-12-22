package com.scrcpy.remote.companion;

import android.content.ComponentName;
import android.content.Context;
import android.content.pm.PackageManager;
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
import android.os.UserHandle;
import android.util.Base64;
import android.util.DisplayMetrics;

import org.xmlpull.v1.XmlPullParser;
import org.xmlpull.v1.XmlPullParserFactory;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * Modular Android-side home-screen & icon-pack renderer.
 * Running inside a real Android Application context ensures OEM theme engines
 * (ColorOS OplusUXIcon, MIUI, OneUI, AdaptiveIcon, VectorDrawable) render authentically!
 */
public final class CompanionIconEngine {

    private static final String OPLUS_UX_BASE_DIR = "/data/oplus/uxicons";
    private static final String[] OEM_THEME_ICON_DIRS = new String[]{
            "/data/theme/icons",
            "/data/oplus/theme/icons",
            "/data/system/theme/icons"
    };

    public static final class LoadedIconPack {
        public final String packageName;
        public final String displayName;
        public final Resources resources;
        public final Resources.Theme theme;
        public final Map<String, String> componentToDrawable = new HashMap<>();
        public final Map<String, String> packageToDrawable = new HashMap<>();
        public final List<String> iconBacks = new ArrayList<>();
        public String iconMask;
        public String iconUpon;
        public float iconScale = 1.0f;

        LoadedIconPack(String packageName, String displayName, Resources resources, Resources.Theme theme) {
            this.packageName = packageName;
            this.displayName = displayName;
            this.resources = resources;
            this.theme = theme;
        }
    }

    public static final class RenderContext {
        public final LoadedIconPack activePack;
        public final Bitmap backBmp;
        public final Bitmap maskBmp;
        public final Bitmap uponBmp;
        public final float colorOsCornerFraction;
        public final boolean skipTheme;
        public final Map<String, Resources> packResCache = new java.util.concurrent.ConcurrentHashMap<>();

        RenderContext(LoadedIconPack activePack, Bitmap backBmp, Bitmap maskBmp, Bitmap uponBmp,
                      float colorOsCornerFraction, boolean skipTheme) {
            this.activePack = activePack;
            this.backBmp = backBmp;
            this.maskBmp = maskBmp;
            this.uponBmp = uponBmp;
            this.colorOsCornerFraction = colorOsCornerFraction;
            this.skipTheme = skipTheme;
            if (activePack != null) {
                packResCache.put(activePack.packageName, activePack.resources);
            }
        }

        public void recycle() {
            if (backBmp != null) backBmp.recycle();
            if (maskBmp != null) maskBmp.recycle();
            if (uponBmp != null) uponBmp.recycle();
        }
    }

    public static RenderContext prepare(
            Context ctx,
            CompanionAppScanner.ScanSnapshot snapshot,
            String mode,
            int iconSize
    ) {
        boolean skipTheme = "orig".equals(mode);
        LoadedIconPack loadedPack = null;

        if (!skipTheme && mode != null) {
            if (mode.startsWith("custom:")) {
                String targetPkg = mode.substring("custom:".length()).trim();
                if (!targetPkg.isEmpty()) {
                    loadedPack = loadIconPack(ctx, targetPkg, findPackLabel(snapshot.iconPacks, targetPkg));
                }
            } else if ("auto".equals(mode)) {
                CompanionAppScanner.IconPackMeta chosen = null;
                for (CompanionAppScanner.IconPackMeta p : snapshot.iconPacks) {
                    if (p.isActive) {
                        chosen = p;
                        break;
                    }
                }
                // Match iOS autoIconPack behavior: if an installed third-party icon pack
                // (e.g. Renkin Pack) is present on the device, actively load and apply it!
                if (chosen == null && !snapshot.iconPacks.isEmpty()) {
                    chosen = snapshot.iconPacks.get(0);
                }
                if (chosen != null) {
                    loadedPack = loadIconPack(ctx, chosen.packageName, chosen.displayName);
                }
            }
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

        float cornerFraction = parseColorOsCornerFraction(ctx);
        return new RenderContext(loadedPack, backBmp, maskBmp, uponBmp, cornerFraction, skipTheme);
    }

    public static String renderIconBase64Png(
            Context ctx,
            CompanionAppScanner.ScanSnapshot snapshot,
            RenderContext rc,
            CompanionAppScanner.AppRecord app,
            int size
    ) {
        Bitmap bmp = renderBitmap(ctx, snapshot, rc, app, size);
        if (bmp == null) return null;
        try {
            ByteArrayOutputStream baos = new ByteArrayOutputStream(4096);
            bmp.compress(Bitmap.CompressFormat.PNG, 90, baos);
            return Base64.encodeToString(baos.toByteArray(), Base64.NO_WRAP);
        } finally {
            bmp.recycle();
        }
    }

    public static Bitmap renderBitmap(
            Context ctx,
            CompanionAppScanner.ScanSnapshot snapshot,
            RenderContext rc,
            CompanionAppScanner.AppRecord app,
            int size
    ) {
        PackageManager pm = ctx.getPackageManager();
        UserHandle userHandle = CompanionAppScanner.userHandleOf(app.userId);
        Bitmap resultBitmap = null;
        boolean alreadyThemed = false;

        // Tier 1: ColorOS per-app manual desktop override (`/data/oplus/uxicons/choose/<pkg>.png` or `.cfg`)
        if (!rc.skipTheme) {
            CompanionAppScanner.ChooseOverride ov = snapshot.chooseOverrides.get(app.packageName);
            if (ov != null) {
                resultBitmap = loadChooseOverrideBitmap(pm, ov, rc.packResCache, size);
                if (resultBitmap != null) alreadyThemed = true;
            }
        }

        // Tier 2: Explicitly active/selected third-party Icon Pack (`appfilter.xml`)
        if (resultBitmap == null && !rc.skipTheme && rc.activePack != null) {
            String drawableName = resolveIconPackDrawableName(rc.activePack, app.packageName, app.activityName);
            if (drawableName != null) {
                Drawable d = loadDrawableFromPack(rc.activePack, drawableName);
                if (d != null) {
                    resultBitmap = drawableToBitmap(d, size);
                    alreadyThemed = true;
                }
            }
        }

        // Tier 3: Native Android Application-context System / OEM Theme Engine!
        // Because we run as a real Android App, `LauncherActivityInfo.getBadgedIcon` and
        // `pm.getActivityIcon/getApplicationIcon` directly invoke ColorOS OplusUXIcon,
        // Theme Store icon packs, MIUI/OneUI themes, AdaptiveIcons, and clone badges!
        if (resultBitmap == null && !rc.skipTheme) {
            Drawable drawable = null;
            if (app.launcherInfo != null) {
                try {
                    drawable = app.launcherInfo.getBadgedIcon(DisplayMetrics.DENSITY_XXHIGH);
                } catch (Throwable ignored) {}
                if (drawable == null) {
                    try {
                        drawable = app.launcherInfo.getIcon(DisplayMetrics.DENSITY_XXHIGH);
                    } catch (Throwable ignored) {}
                }
            }
            if (drawable == null && !app.activityName.isEmpty()) {
                try {
                    ComponentName cn = parseComponentName(app.packageName, app.activityName);
                    if (cn != null) drawable = pm.getActivityIcon(cn);
                } catch (Throwable ignored) {}
            }
            if (drawable == null && app.appInfo != null) {
                try {
                    drawable = pm.getApplicationIcon(app.appInfo);
                } catch (Throwable ignored) {}
            }
            if (drawable != null) {
                // Only apply iconback/upon mask when backBmp is present; avoid destructive
                // DST_OUT-only masking that turns unthemed icons black on some icon packs.
                if (rc.activePack != null && rc.backBmp != null) {
                    resultBitmap = compositeWithIconPackMask(drawable, rc.backBmp, rc.maskBmp, rc.uponBmp, rc.activePack.iconScale, size);
                    alreadyThemed = true;
                } else {
                    resultBitmap = drawableToBitmap(drawable, size);
                }
            }
        }

        // Tier 4: ColorOS ART+ / OEM Theme Store directories fallback
        if (resultBitmap == null && !rc.skipTheme) {
            resultBitmap = loadColorOsUxOrThemeBitmap(app.packageName, size);
            if (resultBitmap != null) alreadyThemed = true;
        }

        // Tier 5: Original unbadged app icon (or fallback)
        if (resultBitmap == null) {
            Drawable d = null;
            if (app.appInfo != null) {
                try {
                    d = rc.skipTheme ? app.appInfo.loadUnbadgedIcon(pm) : pm.getApplicationIcon(app.appInfo);
                } catch (Throwable ignored) {}
            }
            if (d == null) {
                try { d = pm.getApplicationIcon(app.packageName); } catch (Throwable ignored) {}
            }
            if (d != null) {
                resultBitmap = drawableToBitmap(d, size);
            }
            // Last-resort software decode directly from package Resources if OEM Drawable threw
            if (resultBitmap == null && app.appInfo != null && app.appInfo.icon != 0) {
                try {
                    Resources appRes = pm.getResourcesForApplication(app.appInfo);
                    BitmapFactory.Options opts = new BitmapFactory.Options();
                    opts.inPreferredConfig = Bitmap.Config.ARGB_8888;
                    Bitmap raw = BitmapFactory.decodeResource(appRes, app.appInfo.icon, opts);
                    if (raw != null) {
                        Bitmap scaled = Bitmap.createScaledBitmap(raw, size, size, true);
                        if (scaled != raw) raw.recycle();
                        resultBitmap = scaled;
                    }
                } catch (Throwable ignored) {}
            }
        }

        if (resultBitmap == null) return null;

        // Apply ColorOS desktop corner radius if icon wasn't already shaped by custom theme/pack
        if (!rc.skipTheme && rc.colorOsCornerFraction > 0f && !alreadyThemed) {
            Bitmap clipped = applyRoundedClip(resultBitmap, rc.colorOsCornerFraction);
            if (clipped != null) {
                resultBitmap.recycle();
                resultBitmap = clipped;
            }
        }

        // Badge cloned user icon if needed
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

    private static ComponentName parseComponentName(String pkg, String act) {
        if (act == null || act.isEmpty()) return null;
        if (act.contains("/")) {
            int sl = act.indexOf('/');
            String p = act.substring(0, sl);
            String c = act.substring(sl + 1);
            if (c.startsWith(".")) c = p + c;
            return new ComponentName(p, c);
        }
        String c = act.startsWith(".") ? (pkg + act) : act;
        return new ComponentName(pkg, c);
    }

    private static Bitmap loadChooseOverrideBitmap(
            PackageManager pm,
            CompanionAppScanner.ChooseOverride ov,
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
        if (CompanionAppScanner.isValidPkg(ov.iconPackPkg) && ov.drawableName != null && !ov.drawableName.isEmpty()) {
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
                        if (bg != null) { c.drawBitmap(bg, null, dst, p); bg.recycle(); }
                        if (fg != null) { c.drawBitmap(fg, null, dst, p); fg.recycle(); }
                        return out;
                    }
                } catch (Throwable ignored) {}
            }
        }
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

    private static float parseColorOsCornerFraction(Context ctx) {
        String raw = CompanionAppScanner.readSetting(ctx, "key_ux_icon_config");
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
        // Guard against Android 8+ HARDWARE Bitmaps which throw when drawn onto a software Canvas
        if (drawable instanceof BitmapDrawable) {
            Bitmap src = ((BitmapDrawable) drawable).getBitmap();
            if (src != null && !src.isRecycled()) {
                Bitmap soft = src;
                if (Build.VERSION.SDK_INT >= 26 && src.getConfig() == Bitmap.Config.HARDWARE) {
                    soft = src.copy(Bitmap.Config.ARGB_8888, false);
                }
                if (soft != null) {
                    Bitmap scaled = Bitmap.createScaledBitmap(soft, size, size, true);
                    if (soft != src && soft != scaled) soft.recycle();
                    return scaled;
                }
            }
        }
        try {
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
                drawable.setBounds((size - w) / 2, (size - h) / 2, (size + w) / 2, (size + h) / 2);
            } else {
                drawable.setBounds(0, 0, size, size);
            }
            drawable.draw(canvas);
            return out;
        } catch (Throwable t) {
            return null;
        }
    }

    private static Bitmap compositeWithIconPackMask(
            Drawable original, Bitmap backBmp, Bitmap maskBmp, Bitmap uponBmp, float scaleFactor, int size
    ) {
        float safeScale = (scaleFactor > 0.35f && scaleFactor <= 1.2f) ? scaleFactor : 0.78f;
        int innerSize = Math.max(24, Math.round(size * safeScale));
        Bitmap iconBmp = drawableToBitmap(original, innerSize);

        Bitmap out = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888);
        Canvas canvas = new Canvas(out);
        Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.FILTER_BITMAP_FLAG);

        if (backBmp != null) canvas.drawBitmap(backBmp, null, new Rect(0, 0, size, size), paint);

        int offset = (size - innerSize) / 2;
        if (maskBmp != null) {
            Bitmap masked = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888);
            Canvas mc = new Canvas(masked);
            mc.drawBitmap(iconBmp, offset, offset, paint);
            Paint mp = new Paint(Paint.ANTI_ALIAS_FLAG | Paint.FILTER_BITMAP_FLAG);
            mp.setXfermode(new PorterDuffXfermode(PorterDuff.Mode.DST_OUT));
            mc.drawBitmap(maskBmp, null, new Rect(0, 0, size, size), mp);
            canvas.drawBitmap(masked, 0, 0, paint);
            masked.recycle();
        } else {
            canvas.drawBitmap(iconBmp, offset, offset, paint);
        }
        iconBmp.recycle();

        if (uponBmp != null) canvas.drawBitmap(uponBmp, null, new Rect(0, 0, size, size), paint);
        return out;
    }

    private static LoadedIconPack loadIconPack(Context ctx, String packPkg, String displayName) {
        try {
            Resources res = null;
            Resources.Theme theme = null;
            try {
                Context packCtx = ctx.createPackageContext(packPkg, 0);
                res = packCtx.getResources();
                theme = packCtx.getTheme();
            } catch (Throwable ignored) {}
            if (res == null) {
                res = ctx.getPackageManager().getResourcesForApplication(packPkg);
            }
            LoadedIconPack pack = new LoadedIconPack(packPkg, displayName != null ? displayName : packPkg, res, theme);

            // Merge ALL standard appfilter locations (res/xml, res/raw, assets) so a stub
            // res/xml/appfilter.xml never prevents parsing a full assets/appfilter.xml!
            int xmlId = res.getIdentifier("appfilter", "xml", packPkg);
            if (xmlId != 0) {
                try (XmlResourceParser xrp = res.getXml(xmlId)) {
                    parseAppFilter(xrp, pack);
                } catch (Throwable ignored) {}
            }
            int rawId = res.getIdentifier("appfilter", "raw", packPkg);
            if (rawId != 0) {
                try (InputStream is = res.openRawResource(rawId)) {
                    XmlPullParser parser = XmlPullParserFactory.newInstance().newPullParser();
                    parser.setInput(is, "UTF-8");
                    parseAppFilter(parser, pack);
                } catch (Throwable ignored) {}
            }
            AssetManager am = res.getAssets();
            for (String path : new String[]{"appfilter.xml", "theme/appfilter.xml", "xml/appfilter.xml"}) {
                try (InputStream is = am.open(path)) {
                    XmlPullParser parser = XmlPullParserFactory.newInstance().newPullParser();
                    parser.setInput(is, "UTF-8");
                    parseAppFilter(parser, pack);
                } catch (Throwable ignored) {}
            }
            return pack;
        } catch (Throwable t) {
            return null;
        }
    }

    private static String normalizeDrawableName(LoadedIconPack pack, String raw) {
        if (raw == null) return null;
        String s = raw.trim();
        if (s.isEmpty()) return null;
        if (s.startsWith("@")) {
            String rest = s.substring(1);
            if (rest.startsWith("drawable/")) return rest.substring("drawable/".length());
            if (rest.startsWith("mipmap/")) return rest.substring("mipmap/".length());
            try {
                int numericId = Integer.parseInt(rest);
                if (numericId != 0) {
                    String entry = pack.resources.getResourceEntryName(numericId);
                    if (entry != null && !entry.isEmpty()) return entry;
                }
            } catch (Throwable ignored) {}
            return null;
        }
        int slash = s.lastIndexOf('/');
        if (slash >= 0 && slash + 1 < s.length()) {
            s = s.substring(slash + 1);
        }
        if (s.endsWith(".png") || s.endsWith(".xml") || s.endsWith(".webp")) {
            s = s.substring(0, s.lastIndexOf('.'));
        }
        return s.isEmpty() ? null : s;
    }

    private static void parseAppFilter(XmlPullParser parser, LoadedIconPack pack) throws Exception {
        int eventType = parser.getEventType();
        while (eventType != XmlPullParser.END_DOCUMENT) {
            if (eventType == XmlPullParser.START_TAG) {
                String tag = parser.getName();
                if ("item".equalsIgnoreCase(tag)) {
                    String comp = null;
                    String pkgAttr = null;
                    String drawable = null;
                    int attrCount = parser.getAttributeCount();
                    for (int i = 0; i < attrCount; i++) {
                        String attrName = parser.getAttributeName(i);
                        if (attrName == null) continue;
                        String lowerAttr = attrName.toLowerCase(Locale.ROOT);
                        if ("component".equals(lowerAttr)) {
                            comp = parser.getAttributeValue(i);
                        } else if ("package".equals(lowerAttr)) {
                            pkgAttr = parser.getAttributeValue(i);
                        } else if ("drawable".equals(lowerAttr)) {
                            if (parser instanceof XmlResourceParser) {
                                int resRef = ((XmlResourceParser) parser).getAttributeResourceValue(i, 0);
                                if (resRef != 0) {
                                    try {
                                        drawable = pack.resources.getResourceEntryName(resRef);
                                    } catch (Throwable ignored) {}
                                }
                            }
                            if (drawable == null || drawable.isEmpty()) {
                                drawable = normalizeDrawableName(pack, parser.getAttributeValue(i));
                            }
                        }
                    }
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
                                String cls = lowerComp.substring(sl + 1);
                                if (cls.startsWith(".")) {
                                    pack.componentToDrawable.put(pkg + "/" + pkg + cls, drawable);
                                } else if (cls.startsWith(pkg + ".")) {
                                    pack.componentToDrawable.put(pkg + "/" + cls.substring(pkg.length()), drawable);
                                }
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
                        String val = normalizeDrawableName(pack, parser.getAttributeValue(i));
                        if (val != null && !val.isEmpty()) pack.iconBacks.add(val);
                    }
                } else if ("iconmask".equalsIgnoreCase(tag)) {
                    String val = parser.getAttributeValue(null, "img1");
                    if (val == null && parser.getAttributeCount() > 0) val = parser.getAttributeValue(0);
                    val = normalizeDrawableName(pack, val);
                    if (val != null && !val.isEmpty()) pack.iconMask = val;
                } else if ("iconupon".equalsIgnoreCase(tag)) {
                    String val = parser.getAttributeValue(null, "img1");
                    if (val == null && parser.getAttributeCount() > 0) val = parser.getAttributeValue(0);
                    val = normalizeDrawableName(pack, val);
                    if (val != null && !val.isEmpty()) pack.iconUpon = val;
                } else if ("scale".equalsIgnoreCase(tag)) {
                    String val = parser.getAttributeValue(null, "factor");
                    if (val != null) {
                        try { pack.iconScale = Float.parseFloat(val); } catch (Throwable ignored) {}
                    }
                }
            }
            eventType = parser.next();
        }
    }

    private static String resolveIconPackDrawableName(LoadedIconPack pack, String pkg, String activity) {
        String lowerPkg = pkg.toLowerCase(Locale.ROOT);
        if (activity != null && !activity.isEmpty()) {
            String p = pkg;
            String c = activity;
            if (activity.contains("/")) {
                int sl = activity.indexOf('/');
                p = activity.substring(0, sl);
                c = activity.substring(sl + 1);
            }
            String fullCls = c.startsWith(".") ? (p + c) : c;
            String shortCls = fullCls.startsWith(p + ".") ? fullCls.substring(p.length()) : c;

            String d = pack.componentToDrawable.get((p + "/" + fullCls).toLowerCase(Locale.ROOT));
            if (d != null) return d;
            d = pack.componentToDrawable.get((p + "/" + shortCls).toLowerCase(Locale.ROOT));
            if (d != null) return d;
        }
        String d = pack.packageToDrawable.get(lowerPkg);
        if (d != null) return d;
        String underscored = lowerPkg.replace('.', '_');
        if (pack.resources.getIdentifier(underscored, "drawable", pack.packageName) != 0) return underscored;
        return null;
    }

    private static Drawable loadDrawableFromPack(LoadedIconPack pack, String name) {
        try {
            int resId = pack.resources.getIdentifier(name, "drawable", pack.packageName);
            if (resId == 0) resId = pack.resources.getIdentifier(name, "mipmap", pack.packageName);
            if (resId == 0) return null;
            return pack.resources.getDrawable(resId, pack.theme);
        } catch (Throwable t) {
            return null;
        }
    }

    private static Bitmap loadDrawableBitmapFromPack(LoadedIconPack pack, String name, int size) {
        Drawable d = loadDrawableFromPack(pack, name);
        return d != null ? drawableToBitmap(d, size) : null;
    }

    private static String findPackLabel(List<CompanionAppScanner.IconPackMeta> packs, String pkg) {
        for (CompanionAppScanner.IconPackMeta p : packs) {
            if (p.packageName.equals(pkg)) return p.displayName;
        }
        return pkg;
    }
}
