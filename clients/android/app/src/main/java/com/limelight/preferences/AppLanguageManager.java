package com.limelight.preferences;

import android.content.Context;
import android.content.SharedPreferences;
import android.content.res.Configuration;
import android.content.res.Resources;
import android.os.Build;
import android.os.LocaleList;

import java.util.Locale;

/**
 * Manages SideLantern's in-app language override (Follow System / Simplified Chinese / English)
 * and build version display formatting.
 */
public final class AppLanguageManager {
    public static final String LANG_SYSTEM = "system";
    public static final String LANG_ZH_CN = "zh-CN";
    public static final String LANG_EN = "en";

    static final String PREFS_NAME = "sidelantern_app_settings";
    static final String KEY_APP_LANGUAGE = "app_language";

    private AppLanguageManager() {}

    public static String normalizeLanguage(String raw) {
        if (raw == null) {
            return LANG_SYSTEM;
        }
        String trimmed = raw.trim();
        if (trimmed.isEmpty() || LANG_SYSTEM.equalsIgnoreCase(trimmed)) {
            return LANG_SYSTEM;
        }
        if (LANG_ZH_CN.equalsIgnoreCase(trimmed)
                || "zh_CN".equalsIgnoreCase(trimmed)
                || "zh-Hans".equalsIgnoreCase(trimmed)
                || "zh".equalsIgnoreCase(trimmed)) {
            return LANG_ZH_CN;
        }
        String lower = trimmed.toLowerCase(Locale.US);
        if (LANG_EN.equals(lower) || lower.startsWith("en-") || lower.startsWith("en_")) {
            return LANG_EN;
        }
        return LANG_SYSTEM;
    }

    public static Locale resolveLocale(String langCode, Locale systemLocale) {
        Locale fallback = systemLocale != null ? systemLocale : Locale.getDefault();
        String normalized = normalizeLanguage(langCode);
        if (LANG_ZH_CN.equals(normalized)) {
            return Locale.SIMPLIFIED_CHINESE;
        }
        if (LANG_EN.equals(normalized)) {
            return Locale.ENGLISH;
        }
        return fallback;
    }

    public static String getLanguage(Context context) {
        if (context == null) {
            return LANG_SYSTEM;
        }
        SharedPreferences prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        return normalizeLanguage(prefs.getString(KEY_APP_LANGUAGE, LANG_SYSTEM));
    }

    public static void setLanguage(Context context, String langCode) {
        if (context == null) {
            return;
        }
        String normalized = normalizeLanguage(langCode);
        SharedPreferences prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        prefs.edit().putString(KEY_APP_LANGUAGE, normalized).commit();
    }

    public static Locale getSystemDefaultLocale(Context context) {
        return readLiveSystemLocale(context);
    }

    private static Locale readLiveSystemLocale(Context base) {
        Locale detected = null;
        if (base != null) {
            try {
                detected = extractPrimaryLocale(base.getResources().getConfiguration());
            } catch (Throwable ignored) {
                // Pure JVM test or unavailable context resources
            }
        }
        if (detected == null) {
            try {
                Configuration sysConfig = Resources.getSystem().getConfiguration();
                detected = extractPrimaryLocale(sysConfig);
            } catch (Throwable ignored) {
                // Pure JVM test or unavailable system resources
            }
        }
        return detected != null ? detected : Locale.getDefault();
    }

    private static Locale extractPrimaryLocale(Configuration config) {
        if (config == null) {
            return null;
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            LocaleList locales = config.getLocales();
            if (locales != null && !locales.isEmpty()) {
                return locales.get(0);
            }
        }
        return config.locale;
    }

    public static Context wrapContext(Context base) {
        if (base == null) {
            return null;
        }
        String lang = getLanguage(base);
        Locale liveSystemLocale = readLiveSystemLocale(base);
        if (LANG_SYSTEM.equals(lang)) {
            Locale.setDefault(liveSystemLocale);
            return base;
        }

        Locale targetLocale = resolveLocale(lang, liveSystemLocale);
        Locale.setDefault(targetLocale);

        // Use an empty override Configuration setting ONLY locale fields so uiMode
        // (Dark/Light), orientation, screenSize, and fontScale stay dynamic on runtime changes.
        Configuration config = new Configuration();
        config.fontScale = 0;
        config.setLocale(targetLocale);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            config.setLocales(new LocaleList(targetLocale));
        }
        config.setLayoutDirection(targetLocale);
        return base.createConfigurationContext(config);
    }

    public static String formatVersionDisplay(String versionName, int versionCode) {
        String safeVersion = (versionName != null && !versionName.trim().isEmpty())
                ? versionName.trim()
                : "unknown";
        if (versionCode > 0) {
            return safeVersion + " (" + versionCode + ")";
        }
        return safeVersion;
    }

    public static String formatBuildSummary(String versionName, int versionCode, String gitCommit) {
        String versionDisplay = formatVersionDisplay(versionName, versionCode);
        String safeCommit = (gitCommit != null && !gitCommit.trim().isEmpty())
                ? gitCommit.trim()
                : "unknown";
        return "SideLantern " + versionDisplay + " · " + safeCommit;
    }
}
