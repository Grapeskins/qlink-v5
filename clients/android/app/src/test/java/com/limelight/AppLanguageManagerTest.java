package com.limelight;

import com.limelight.preferences.AppLanguageManager;

import org.junit.Test;

import java.util.Locale;

import static org.junit.Assert.assertEquals;

public class AppLanguageManagerTest {

    @Test
    public void normalizeLanguageHandlesValidVariantsAndDefaultsToSystem() {
        assertEquals(AppLanguageManager.LANG_SYSTEM, AppLanguageManager.normalizeLanguage(null));
        assertEquals(AppLanguageManager.LANG_SYSTEM, AppLanguageManager.normalizeLanguage(""));
        assertEquals(AppLanguageManager.LANG_SYSTEM, AppLanguageManager.normalizeLanguage("   "));
        assertEquals(AppLanguageManager.LANG_SYSTEM, AppLanguageManager.normalizeLanguage("system"));
        assertEquals(AppLanguageManager.LANG_SYSTEM, AppLanguageManager.normalizeLanguage("SYSTEM"));
        assertEquals(AppLanguageManager.LANG_SYSTEM, AppLanguageManager.normalizeLanguage("fr-FR"));
        assertEquals(AppLanguageManager.LANG_SYSTEM, AppLanguageManager.normalizeLanguage("invalid"));

        assertEquals(AppLanguageManager.LANG_ZH_CN, AppLanguageManager.normalizeLanguage("zh-CN"));
        assertEquals(AppLanguageManager.LANG_ZH_CN, AppLanguageManager.normalizeLanguage("zh-cn"));
        assertEquals(AppLanguageManager.LANG_ZH_CN, AppLanguageManager.normalizeLanguage("zh_CN"));
        assertEquals(AppLanguageManager.LANG_ZH_CN, AppLanguageManager.normalizeLanguage("zh-Hans"));
        assertEquals(AppLanguageManager.LANG_ZH_CN, AppLanguageManager.normalizeLanguage("zh"));
        assertEquals(AppLanguageManager.LANG_ZH_CN, AppLanguageManager.normalizeLanguage("  zh-CN  "));

        assertEquals(AppLanguageManager.LANG_EN, AppLanguageManager.normalizeLanguage("en"));
        assertEquals(AppLanguageManager.LANG_EN, AppLanguageManager.normalizeLanguage("EN"));
        assertEquals(AppLanguageManager.LANG_EN, AppLanguageManager.normalizeLanguage("en-US"));
        assertEquals(AppLanguageManager.LANG_EN, AppLanguageManager.normalizeLanguage("en_GB"));
    }

    @Test
    public void resolveLocaleSupportsExplicitOverridesAndRestoresSystemLocale() {
        Locale systemLocale = Locale.JAPAN;

        assertEquals(Locale.SIMPLIFIED_CHINESE,
                AppLanguageManager.resolveLocale(AppLanguageManager.LANG_ZH_CN, systemLocale));
        assertEquals(Locale.ENGLISH,
                AppLanguageManager.resolveLocale(AppLanguageManager.LANG_EN, systemLocale));
        assertEquals(systemLocale,
                AppLanguageManager.resolveLocale(AppLanguageManager.LANG_SYSTEM, systemLocale));
        assertEquals(systemLocale,
                AppLanguageManager.resolveLocale("unknown", systemLocale));
        assertEquals(systemLocale,
                AppLanguageManager.resolveLocale(null, systemLocale));

        // Simulate switching: system -> zh-CN -> en -> system
        Locale step1 = AppLanguageManager.resolveLocale(AppLanguageManager.LANG_ZH_CN, systemLocale);
        Locale step2 = AppLanguageManager.resolveLocale(AppLanguageManager.LANG_EN, systemLocale);
        Locale step3 = AppLanguageManager.resolveLocale(AppLanguageManager.LANG_SYSTEM, systemLocale);
        assertEquals(Locale.SIMPLIFIED_CHINESE, step1);
        assertEquals(Locale.ENGLISH, step2);
        assertEquals(Locale.JAPAN, step3);
    }

    @Test
    public void resolveLocaleFallsBackToDefaultWhenSystemLocaleIsNull() {
        Locale previousDefault = Locale.getDefault();
        try {
            Locale.setDefault(Locale.GERMANY);
            assertEquals(Locale.GERMANY,
                    AppLanguageManager.resolveLocale(AppLanguageManager.LANG_SYSTEM, null));
            assertEquals(Locale.SIMPLIFIED_CHINESE,
                    AppLanguageManager.resolveLocale(AppLanguageManager.LANG_ZH_CN, null));
            assertEquals(Locale.ENGLISH,
                    AppLanguageManager.resolveLocale(AppLanguageManager.LANG_EN, null));
        } finally {
            Locale.setDefault(previousDefault);
        }
    }

    @Test
    public void formatVersionDisplayFormatsNameAndCodeCleanly() {
        assertEquals("0.0.4-rc.1 (319)",
                AppLanguageManager.formatVersionDisplay("0.0.4-rc.1", 319));
        assertEquals("1.2.3 (42)",
                AppLanguageManager.formatVersionDisplay(" 1.2.3 ", 42));
        assertEquals("1.0.0",
                AppLanguageManager.formatVersionDisplay("1.0.0", 0));
        assertEquals("unknown (319)",
                AppLanguageManager.formatVersionDisplay("", 319));
        assertEquals("unknown",
                AppLanguageManager.formatVersionDisplay(null, -1));
    }

    @Test
    public void formatBuildSummaryIncludesAppVersionAndCommit() {
        assertEquals("SideLantern 0.0.4-rc.1 (319) · 40fc06041",
                AppLanguageManager.formatBuildSummary("0.0.4-rc.1", 319, "40fc06041"));
        assertEquals("SideLantern 0.0.4-rc.1 (319) · 40fc06041-dirty",
                AppLanguageManager.formatBuildSummary("0.0.4-rc.1", 319, " 40fc06041-dirty "));
        assertEquals("SideLantern 0.0.4-rc.1 (319) · unknown",
                AppLanguageManager.formatBuildSummary("0.0.4-rc.1", 319, ""));
        assertEquals("SideLantern 0.0.4-rc.1 (319) · unknown",
                AppLanguageManager.formatBuildSummary("0.0.4-rc.1", 319, null));
    }
}
