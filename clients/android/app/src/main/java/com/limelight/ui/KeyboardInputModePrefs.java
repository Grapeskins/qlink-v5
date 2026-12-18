package com.limelight.ui;

import android.content.Context;
import android.content.SharedPreferences;
import android.preference.PreferenceManager;

/**
 * Persistence helper for the keyboard input mode preference ({@value #PREF_KEY_COMPOSE_MODE}).
 * Defaults to Compose Mode ({@code true}) on fresh installs.
 */
public final class KeyboardInputModePrefs {
    public static final String PREF_KEY_COMPOSE_MODE = "keyboard_compose_mode";
    public static final boolean DEFAULT_COMPOSE_MODE = true;
    public static final String PREF_KEY_COMPOSE_AUTO_SUBMIT = "keyboard_compose_auto_submit";
    public static final boolean DEFAULT_COMPOSE_AUTO_SUBMIT = false;

    public interface BooleanStorage {
        boolean getBoolean(String key, boolean defaultValue);
        void putBoolean(String key, boolean value);
    }

    private KeyboardInputModePrefs() {
    }

    public static boolean isComposeModeEnabled(Context context) {
        if (context == null) {
            return DEFAULT_COMPOSE_MODE;
        }
        SharedPreferences prefs = PreferenceManager.getDefaultSharedPreferences(context.getApplicationContext());
        return prefs.getBoolean(PREF_KEY_COMPOSE_MODE, DEFAULT_COMPOSE_MODE);
    }

    public static void setComposeModeEnabled(Context context, boolean enabled) {
        if (context == null) {
            return;
        }
        SharedPreferences prefs = PreferenceManager.getDefaultSharedPreferences(context.getApplicationContext());
        prefs.edit().putBoolean(PREF_KEY_COMPOSE_MODE, enabled).apply();
    }

    public static boolean isComposeModeEnabled(BooleanStorage storage) {
        if (storage == null) {
            return DEFAULT_COMPOSE_MODE;
        }
        return storage.getBoolean(PREF_KEY_COMPOSE_MODE, DEFAULT_COMPOSE_MODE);
    }

    public static void setComposeModeEnabled(BooleanStorage storage, boolean enabled) {
        if (storage == null) {
            return;
        }
        storage.putBoolean(PREF_KEY_COMPOSE_MODE, enabled);
    }

    public static boolean isComposeAutoSubmitEnabled(Context context) {
        if (context == null) {
            return DEFAULT_COMPOSE_AUTO_SUBMIT;
        }
        SharedPreferences prefs = PreferenceManager.getDefaultSharedPreferences(context.getApplicationContext());
        return prefs.getBoolean(PREF_KEY_COMPOSE_AUTO_SUBMIT, DEFAULT_COMPOSE_AUTO_SUBMIT);
    }

    public static void setComposeAutoSubmitEnabled(Context context, boolean enabled) {
        if (context == null) {
            return;
        }
        SharedPreferences prefs = PreferenceManager.getDefaultSharedPreferences(context.getApplicationContext());
        prefs.edit().putBoolean(PREF_KEY_COMPOSE_AUTO_SUBMIT, enabled).apply();
    }

    public static boolean isComposeAutoSubmitEnabled(BooleanStorage storage) {
        if (storage == null) {
            return DEFAULT_COMPOSE_AUTO_SUBMIT;
        }
        return storage.getBoolean(PREF_KEY_COMPOSE_AUTO_SUBMIT, DEFAULT_COMPOSE_AUTO_SUBMIT);
    }

    public static void setComposeAutoSubmitEnabled(BooleanStorage storage, boolean enabled) {
        if (storage == null) {
            return;
        }
        storage.putBoolean(PREF_KEY_COMPOSE_AUTO_SUBMIT, enabled);
    }
}
