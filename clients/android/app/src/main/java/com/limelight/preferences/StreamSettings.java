package com.limelight.preferences;

import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.media.MediaCodecInfo;
import android.os.Build;
import android.os.Bundle;
import android.app.Activity;
import android.os.Handler;
import android.os.Vibrator;
import android.preference.CheckBoxPreference;
import android.preference.ListPreference;
import android.preference.Preference;
import android.preference.PreferenceCategory;
import android.preference.PreferenceFragment;
import android.preference.PreferenceGroup;
import android.preference.PreferenceManager;
import android.preference.PreferenceScreen;
import android.util.DisplayMetrics;
import android.util.Range;
import android.view.Display;
import android.view.DisplayCutout;
import android.view.LayoutInflater;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowInsets;

import com.limelight.LimeLog;
import com.limelight.PcView;
import com.limelight.R;
import com.limelight.binding.video.MediaCodecHelper;
import com.limelight.ui.SideLanternTheme;
import com.limelight.ui.TvFocusHelper;
import com.limelight.utils.Dialog;
import com.limelight.utils.UiHelper;

import android.widget.ListView;
import android.widget.TextView;

import java.lang.reflect.Method;
import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashSet;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

public class StreamSettings extends Activity {
    public static final List<String> NON_TOUCHSCREEN_REMOVED_KEYS = Collections.unmodifiableList(Arrays.asList(
            "list_touch_mode",
            "checkbox_show_onscreen_controls",
            "checkbox_vibrate_osc",
            "checkbox_only_show_L3R3",
            "checkbox_show_guide_button",
            "seekbar_osc_opacity",
            "delete_osc_layout"
    ));

    private PreferenceConfiguration previousPrefs;
    private int previousDisplayPixelCount;

    // HACK for Android 9
    static DisplayCutout displayCutoutP;

    void reloadSettings() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Display display = getWindowManager().getDefaultDisplay();
            if (display != null) {
                Display.Mode mode = display.getMode();
                if (mode != null) {
                    previousDisplayPixelCount = mode.getPhysicalWidth() * mode.getPhysicalHeight();
                }
            }
        }
        getFragmentManager().beginTransaction().replace(
                R.id.stream_settings, new SettingsFragment()
        ).commitAllowingStateLoss();
    }

    @Override
    protected void attachBaseContext(Context newBase) {
        super.attachBaseContext(AppLanguageManager.wrapContext(newBase));
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        previousPrefs = PreferenceConfiguration.readPreferences(this);

        UiHelper.setLocale(this);

        setContentView(R.layout.activity_stream_settings);

        UiHelper.notifyNewRootView(this);
        SideLanternTheme.applySystemBarAppearance(this);

        View rootView = findViewById(R.id.settings_root);
        if (rootView != null) {
            rootView.setBackgroundColor(SideLanternTheme.background(this));
        }
        View topBar = findViewById(R.id.settings_top_bar);
        if (topBar != null) {
            topBar.setBackgroundColor(SideLanternTheme.surface(this));
            if (topBar instanceof ViewGroup) {
                TvFocusHelper.allowChildFocusOverflow((ViewGroup) topBar);
            }
        }
        View divider = findViewById(R.id.settings_divider);
        if (divider != null) {
            divider.setBackgroundColor(SideLanternTheme.divider(this));
        }
        TextView backBtn = findViewById(R.id.settings_back_btn);
        if (backBtn != null) {
            backBtn.setTextColor(SideLanternTheme.textPrimary(this));
            backBtn.setOnClickListener(v -> finish());
            TvFocusHelper.applyFocusRing(backBtn, 10f);
        }
        TextView titleTv = findViewById(R.id.settings_title);
        if (titleTv != null) {
            titleTv.setTextColor(SideLanternTheme.textPrimary(this));
        }
    }

    @Override
    public void onAttachedToWindow() {
        super.onAttachedToWindow();

        // We have to use this hack on Android 9 because we don't have Display.getCutout()
        // which was added in Android 10.
        if (Build.VERSION.SDK_INT == Build.VERSION_CODES.P) {
            // Insets can be null when the activity is recreated on screen rotation
            // https://stackoverflow.com/questions/61241255/windowinsets-getdisplaycutout-is-null-everywhere-except-within-onattachedtowindo
            WindowInsets insets = getWindow().getDecorView().getRootWindowInsets();
            if (insets != null) {
                displayCutoutP = insets.getDisplayCutout();
            }
        }

        reloadSettings();
    }

    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Display display = getWindowManager().getDefaultDisplay();
            Display.Mode mode = display != null ? display.getMode() : null;

            // If the display's physical pixel count has changed, we consider that it's a new display
            // and we should reload our settings (which include display-dependent values).
            //
            // NB: We aren't using displayId here because that stays the same (DEFAULT_DISPLAY) when
            // switching between screens on a foldable device.
            if (mode != null && mode.getPhysicalWidth() * mode.getPhysicalHeight() != previousDisplayPixelCount) {
                reloadSettings();
            }
        }
    }

    @Override
    // NOTE: This will NOT be called on Android 13+ with android:enableOnBackInvokedCallback="true"
    public void onBackPressed() {
        finish();

        // Language changes are handled via configuration changes in Android 13+,
        // so manual activity relaunching is no longer required.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            PreferenceConfiguration newPrefs = PreferenceConfiguration.readPreferences(this);
            if (!newPrefs.language.equals(previousPrefs.language)) {
                // Restart the PC view to apply UI changes
                Intent intent = new Intent(this, PcView.class);
                intent.setFlags(Intent.FLAG_ACTIVITY_CLEAR_TASK | Intent.FLAG_ACTIVITY_NEW_TASK);
                startActivity(intent, null);
            }
        }
    }

    public static class SettingsFragment extends PreferenceFragment {
        private int nativeResolutionStartIndex = Integer.MAX_VALUE;
        private boolean nativeFramerateShown = false;

        private void setValue(String preferenceKey, String value) {
            ListPreference pref = (ListPreference) findPreference(preferenceKey);
            if (pref != null) {
                pref.setValue(value);
            }
        }

        private void appendPreferenceEntry(ListPreference pref, String newEntryName, String newEntryValue) {
            if (pref == null || pref.getEntries() == null || pref.getEntryValues() == null) {
                return;
            }
            CharSequence[] newEntries = Arrays.copyOf(pref.getEntries(), pref.getEntries().length + 1);
            CharSequence[] newValues = Arrays.copyOf(pref.getEntryValues(), pref.getEntryValues().length + 1);

            // Add the new option
            newEntries[newEntries.length - 1] = newEntryName;
            newValues[newValues.length - 1] = newEntryValue;

            pref.setEntries(newEntries);
            pref.setEntryValues(newValues);
        }

        private void addNativeResolutionEntry(int nativeWidth, int nativeHeight, boolean insetsRemoved, boolean portrait) {
            ListPreference pref = (ListPreference) findPreference(PreferenceConfiguration.RESOLUTION_PREF_STRING);
            if (pref == null || pref.getEntryValues() == null || pref.getEntries() == null) {
                return;
            }

            String newName;

            if (insetsRemoved) {
                newName = getResources().getString(R.string.resolution_prefix_native_fullscreen);
            }
            else {
                newName = getResources().getString(R.string.resolution_prefix_native);
            }

            if (PreferenceConfiguration.isSquarishScreen(nativeWidth, nativeHeight)) {
                if (portrait) {
                    newName += " " + getResources().getString(R.string.resolution_prefix_native_portrait);
                }
                else {
                    newName += " " + getResources().getString(R.string.resolution_prefix_native_landscape);
                }
            }

            newName += " ("+nativeWidth+"x"+nativeHeight+")";

            String newValue = nativeWidth+"x"+nativeHeight;

            // Check if the native resolution is already present
            for (CharSequence value : pref.getEntryValues()) {
                if (newValue.equals(value.toString())) {
                    // It is present in the default list, so don't add it again
                    return;
                }
            }

            if (pref.getEntryValues().length < nativeResolutionStartIndex) {
                nativeResolutionStartIndex = pref.getEntryValues().length;
            }
            appendPreferenceEntry(pref, newName, newValue);
        }

        private void addNativeResolutionEntries(int nativeWidth, int nativeHeight, boolean insetsRemoved) {
            if (PreferenceConfiguration.isSquarishScreen(nativeWidth, nativeHeight)) {
                addNativeResolutionEntry(nativeHeight, nativeWidth, insetsRemoved, true);
            }
            addNativeResolutionEntry(nativeWidth, nativeHeight, insetsRemoved, false);
        }

        private void addNativeFrameRateEntry(float framerate) {
            int frameRateRounded = Math.round(framerate);
            if (frameRateRounded == 0) {
                return;
            }

            ListPreference pref = (ListPreference) findPreference(PreferenceConfiguration.FPS_PREF_STRING);
            if (pref == null || pref.getEntryValues() == null || pref.getEntries() == null) {
                return;
            }
            String fpsValue = Integer.toString(frameRateRounded);
            String fpsName = getResources().getString(R.string.resolution_prefix_native) +
                    " (" + fpsValue + " " + getResources().getString(R.string.fps_suffix_fps) + ")";

            // Check if the native frame rate is already present
            for (CharSequence value : pref.getEntryValues()) {
                if (fpsValue.equals(value.toString())) {
                    // It is present in the default list, so don't add it again
                    nativeFramerateShown = false;
                    return;
                }
            }

            appendPreferenceEntry(pref, fpsName, fpsValue);
            nativeFramerateShown = true;
        }

        private void removeValue(String preferenceKey, String value, Runnable onMatched) {
            ListPreference pref = (ListPreference) findPreference(preferenceKey);
            if (pref == null || value == null) {
                return;
            }
            CharSequence[] oldEntries = pref.getEntries();
            CharSequence[] oldValues = pref.getEntryValues();
            if (oldEntries == null || oldValues == null || oldEntries.length != oldValues.length) {
                return;
            }

            int matchingCount = 0;

            // Count the number of matching entries we'll be removing
            for (CharSequence seq : oldValues) {
                if (seq != null && seq.toString().equalsIgnoreCase(value)) {
                    matchingCount++;
                }
            }
            if (matchingCount == 0) {
                return;
            }

            // Create the new arrays
            CharSequence[] entries = new CharSequence[oldEntries.length - matchingCount];
            CharSequence[] entryValues = new CharSequence[oldValues.length - matchingCount];
            int outIndex = 0;
            for (int i = 0; i < oldValues.length; i++) {
                if (oldValues[i] != null && oldValues[i].toString().equalsIgnoreCase(value)) {
                    // Skip matching values
                    continue;
                }

                entries[outIndex] = oldEntries[i];
                entryValues[outIndex] = oldValues[i];
                outIndex++;
            }

            if (value.equalsIgnoreCase(pref.getValue()) && onMatched != null) {
                onMatched.run();
            }

            // Update the preference with the new list
            pref.setEntries(entries);
            pref.setEntryValues(entryValues);
        }

        private void resetBitrateToDefault(SharedPreferences prefs, String res, String fps) {
            if (res == null) {
                res = prefs.getString(PreferenceConfiguration.RESOLUTION_PREF_STRING, PreferenceConfiguration.DEFAULT_RESOLUTION);
            }
            if (fps == null) {
                fps = prefs.getString(PreferenceConfiguration.FPS_PREF_STRING, PreferenceConfiguration.DEFAULT_FPS);
            }

            prefs.edit()
                    .putInt(PreferenceConfiguration.BITRATE_PREF_STRING,
                            PreferenceConfiguration.getDefaultBitrate(res, fps))
                    .apply();
        }

        @Override
        public View onCreateView(LayoutInflater inflater, ViewGroup container, Bundle savedInstanceState) {
            View view = super.onCreateView(inflater, container, savedInstanceState);
            if (view != null) {
                UiHelper.applyStatusBarPadding(view);
            }
            if (view != null && getActivity() != null) {
                View list = view.findViewById(android.R.id.list);
                if (list instanceof ListView) {
                    ListView listView = (ListView) list;
                    listView.setSelector(TvFocusHelper.createListSelectorDrawable(getActivity()));
                    listView.setDrawSelectorOnTop(true);
                    if (UiHelper.isTelevision(getActivity())) {
                        listView.post(listView::requestFocus);
                    }
                }
            }
            return view;
        }

        private void removePreferenceByKey(PreferenceScreen screen, String key) {
            if (screen == null || key == null) {
                return;
            }
            // Two-pass collect-then-remove so we never mutate a PreferenceGroup while iterating,
            // and so transitive dependents (including keyless ones and dependents of removed
            // PreferenceGroup descendants) are always pruned before Preference.registerDependency().
            final Set<String> removedKeys = new HashSet<>();
            final ArrayDeque<String> pendingKeys = new ArrayDeque<>();
            final Map<Preference, PreferenceGroup> toRemove = new IdentityHashMap<>();

            Preference target = findPreference(key);
            if (target != null) {
                PreferenceGroup parent = findParentGroup(screen, target);
                if (parent != null) {
                    toRemove.put(target, parent);
                }
                enqueueKeysInSubtree(target, removedKeys, pendingKeys);
            } else if (removedKeys.add(key)) {
                pendingKeys.add(key);
            }

            while (!pendingKeys.isEmpty()) {
                String depKey = pendingKeys.poll();
                collectDependents(screen, depKey, removedKeys, pendingKeys, toRemove);
            }

            for (Map.Entry<Preference, PreferenceGroup> entry : toRemove.entrySet()) {
                entry.getValue().removePreference(entry.getKey());
            }
        }

        private void enqueueKeysInSubtree(Preference pref, Set<String> seenKeys, ArrayDeque<String> queue) {
            if (pref == null) {
                return;
            }
            String prefKey = pref.getKey();
            if (prefKey != null && seenKeys.add(prefKey)) {
                queue.add(prefKey);
            }
            if (pref instanceof PreferenceGroup) {
                PreferenceGroup group = (PreferenceGroup) pref;
                for (int i = 0; i < group.getPreferenceCount(); i++) {
                    enqueueKeysInSubtree(group.getPreference(i), seenKeys, queue);
                }
            }
        }

        private void collectDependents(PreferenceGroup group,
                                       String dependencyKey,
                                       Set<String> seenKeys,
                                       ArrayDeque<String> queue,
                                       Map<Preference, PreferenceGroup> toRemove) {
            if (group == null || dependencyKey == null) {
                return;
            }
            for (int i = 0; i < group.getPreferenceCount(); i++) {
                Preference child = group.getPreference(i);
                if (child == null) {
                    continue;
                }
                if (!toRemove.containsKey(child) && dependencyKey.equals(child.getDependency())) {
                    toRemove.put(child, group);
                    enqueueKeysInSubtree(child, seenKeys, queue);
                } else if (child instanceof PreferenceGroup) {
                    collectDependents((PreferenceGroup) child, dependencyKey, seenKeys, queue, toRemove);
                }
            }
        }

        private PreferenceGroup findParentGroup(PreferenceGroup group, Preference target) {
            if (group == null || target == null) {
                return null;
            }
            for (int i = 0; i < group.getPreferenceCount(); i++) {
                Preference child = group.getPreference(i);
                if (child == target) {
                    return group;
                }
                if (child instanceof PreferenceGroup) {
                    PreferenceGroup found = findParentGroup((PreferenceGroup) child, target);
                    if (found != null) {
                        return found;
                    }
                }
            }
            return null;
        }

        @Override
        public void onCreate(Bundle savedInstanceState) {
            super.onCreate(savedInstanceState);

            // Seed Remote (Tailscale) bitrate before inflating preferences so SeekBarPreference
            // displays the real default on first open without overwriting any existing value.
            SharedPreferences defaultPrefs = PreferenceManager.getDefaultSharedPreferences(getActivity());
            PreferenceConfiguration currentConfig = PreferenceConfiguration.readPreferences(getActivity());
            PreferenceConfiguration.ensureRemoteBitrateSeeded(defaultPrefs, currentConfig.bitrate);

            addPreferencesFromResource(R.xml.preferences);
            PreferenceScreen screen = getPreferenceScreen();

            // Hide touch-only & on-screen controls on non-touchscreen devices and Android TV
            if (!getActivity().getPackageManager().hasSystemFeature(PackageManager.FEATURE_TOUCHSCREEN)
                    || UiHelper.isTelevision(getActivity())) {
                for (String key : NON_TOUCHSCREEN_REMOVED_KEYS) {
                    removePreferenceByKey(screen, key);
                }
            }

            // Hide remote desktop mouse mode on pre-Oreo (which doesn't have pointer capture)
            // and NVIDIA SHIELD devices (which support raw mouse input in pointer capture mode)
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                    getActivity().getPackageManager().hasSystemFeature("com.nvidia.feature.shield")) {
                removePreferenceByKey(screen, "checkbox_absolute_mouse_mode");
            }

            // Hide gamepad motion sensor option when running on OSes before Android 12.
            // Support for motion, LED, battery, and other extensions were introduced in S.
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
                removePreferenceByKey(screen, "checkbox_gamepad_motion_sensors");
            }

            // Hide gamepad motion sensor fallback option if the device has no gyro or accelerometer
            if (!getActivity().getPackageManager().hasSystemFeature(PackageManager.FEATURE_SENSOR_ACCELEROMETER) &&
                    !getActivity().getPackageManager().hasSystemFeature(PackageManager.FEATURE_SENSOR_GYROSCOPE)) {
                removePreferenceByKey(screen, "checkbox_gamepad_motion_fallback");
            }

            // Hide USB driver options on devices without USB host support
            if (!getActivity().getPackageManager().hasSystemFeature(PackageManager.FEATURE_USB_HOST)) {
                removePreferenceByKey(screen, "checkbox_usb_bind_all");
                removePreferenceByKey(screen, "checkbox_usb_driver");
            }

            // Remove PiP mode on devices pre-Oreo, where the feature is not available (some low RAM devices),
            // and on Fire OS where it violates the Amazon App Store guidelines for some reason.
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                    !getActivity().getPackageManager().hasSystemFeature("android.software.picture_in_picture") ||
                    getActivity().getPackageManager().hasSystemFeature("com.amazon.software.fireos")) {
                removePreferenceByKey(screen, "checkbox_enable_pip");
            }

            // Remove the vibration options if the device can't vibrate
            Vibrator vibrator = (Vibrator) getActivity().getSystemService(Context.VIBRATOR_SERVICE);
            if (vibrator == null || !vibrator.hasVibrator()) {
                removePreferenceByKey(screen, "checkbox_vibrate_fallback");
                removePreferenceByKey(screen, "seekbar_vibrate_fallback_strength");
                removePreferenceByKey(screen, "checkbox_vibrate_osc");
            }
            else if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O || !vibrator.hasAmplitudeControl()) {
                // Remove the vibration strength selector if the device doesn't have amplitude control
                removePreferenceByKey(screen, "seekbar_vibrate_fallback_strength");
            }

            Display display = getActivity().getWindowManager().getDefaultDisplay();
            float maxSupportedFps = display != null ? display.getRefreshRate() : 0f;

            // Hide non-supported resolution/FPS combinations
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                int maxSupportedResW = 0;

                // Add a native resolution with any insets included for users that don't want content
                // behind the notch of their display
                boolean hasInsets = false;
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    DisplayCutout cutout;

                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        // Use the much nicer Display.getCutout() API on Android 10+
                        cutout = display != null ? display.getCutout() : null;
                    }
                    else {
                        // Android 9 only
                        cutout = displayCutoutP;
                    }

                    if (cutout != null && display != null) {
                        int widthInsets = cutout.getSafeInsetLeft() + cutout.getSafeInsetRight();
                        int heightInsets = cutout.getSafeInsetBottom() + cutout.getSafeInsetTop();

                        if (widthInsets != 0 || heightInsets != 0) {
                            DisplayMetrics metrics = new DisplayMetrics();
                            display.getRealMetrics(metrics);

                            int width = Math.max(metrics.widthPixels - widthInsets, metrics.heightPixels - heightInsets);
                            int height = Math.min(metrics.widthPixels - widthInsets, metrics.heightPixels - heightInsets);

                            addNativeResolutionEntries(width, height, false);
                            hasInsets = true;
                        }
                    }
                }

                // Always allow resolutions that are smaller or equal to the active
                // display resolution because decoders can report total non-sense to us.
                // For example, a p201 device reports:
                // AVC Decoder: OMX.amlogic.avc.decoder.awesome
                // HEVC Decoder: OMX.amlogic.hevc.decoder.awesome
                // AVC supported width range: 64 - 384
                // HEVC supported width range: 64 - 544
                Display.Mode[] supportedModes = display != null ? display.getSupportedModes() : null;
                if (supportedModes != null) {
                    for (Display.Mode candidate : supportedModes) {
                        if (candidate == null) {
                            continue;
                        }
                        // Some devices report their dimensions in the portrait orientation
                        // where height > width. Normalize these to the conventional width > height
                        // arrangement before we process them.

                        int width = Math.max(candidate.getPhysicalWidth(), candidate.getPhysicalHeight());
                        int height = Math.min(candidate.getPhysicalWidth(), candidate.getPhysicalHeight());

                        // Some TVs report strange values here, so let's avoid native resolutions on a TV
                        // unless they report greater than 4K resolutions.
                        if (!getActivity().getPackageManager().hasSystemFeature(PackageManager.FEATURE_TELEVISION) ||
                                (width > 3840 || height > 2160)) {
                            addNativeResolutionEntries(width, height, hasInsets);
                        }

                        if ((width >= 3840 || height >= 2160) && maxSupportedResW < 3840) {
                            maxSupportedResW = 3840;
                        }
                        else if ((width >= 2560 || height >= 1440) && maxSupportedResW < 2560) {
                            maxSupportedResW = 2560;
                        }
                        else if ((width >= 1920 || height >= 1080) && maxSupportedResW < 1920) {
                            maxSupportedResW = 1920;
                        }

                        if (candidate.getRefreshRate() > maxSupportedFps) {
                            maxSupportedFps = candidate.getRefreshRate();
                        }
                    }
                }

                // This must be called to do runtime initialization before calling functions that evaluate
                // decoder lists.
                MediaCodecInfo avcDecoder = null;
                MediaCodecInfo hevcDecoder = null;
                try {
                    Context codecCtx = getActivity() != null ? getActivity() : getContext();
                    if (codecCtx != null) {
                        String glRenderer = GlPreferences.readPreferences(codecCtx).glRenderer;
                        MediaCodecHelper.initialize(codecCtx, glRenderer != null ? glRenderer : "");
                        avcDecoder = MediaCodecHelper.findProbableSafeDecoder("video/avc", -1);
                        hevcDecoder = MediaCodecHelper.findProbableSafeDecoder("video/hevc", -1);
                    }
                } catch (Throwable t) {
                    LimeLog.warning("Failed to probe MediaCodec decoders in StreamSettings: " + t.getMessage());
                }

                if (avcDecoder != null) {
                    try {
                        MediaCodecInfo.CodecCapabilities caps = avcDecoder.getCapabilitiesForType("video/avc");
                        MediaCodecInfo.VideoCapabilities videoCaps = caps != null ? caps.getVideoCapabilities() : null;
                        Range<Integer> avcWidthRange = videoCaps != null ? videoCaps.getSupportedWidths() : null;

                        if (avcWidthRange != null) {
                            LimeLog.info("AVC supported width range: " + avcWidthRange.getLower() + " - " + avcWidthRange.getUpper());

                            // If 720p is not reported as supported, ignore all results from this API
                            if (avcWidthRange.contains(1280)) {
                                if (avcWidthRange.contains(3840) && maxSupportedResW < 3840) {
                                    maxSupportedResW = 3840;
                                } else if (avcWidthRange.contains(1920) && maxSupportedResW < 1920) {
                                    maxSupportedResW = 1920;
                                } else if (maxSupportedResW < 1280) {
                                    maxSupportedResW = 1280;
                                }
                            }
                        }
                    } catch (Exception e) {
                        LimeLog.warning("Failed to inspect AVC decoder capabilities: " + e.getMessage());
                    }
                }

                if (hevcDecoder != null) {
                    try {
                        MediaCodecInfo.CodecCapabilities caps = hevcDecoder.getCapabilitiesForType("video/hevc");
                        MediaCodecInfo.VideoCapabilities videoCaps = caps != null ? caps.getVideoCapabilities() : null;
                        Range<Integer> hevcWidthRange = videoCaps != null ? videoCaps.getSupportedWidths() : null;

                        if (hevcWidthRange != null) {
                            LimeLog.info("HEVC supported width range: " + hevcWidthRange.getLower() + " - " + hevcWidthRange.getUpper());

                            // If 720p is not reported as supported, ignore all results from this API
                            if (hevcWidthRange.contains(1280)) {
                                if (hevcWidthRange.contains(3840) && maxSupportedResW < 3840) {
                                    maxSupportedResW = 3840;
                                } else if (hevcWidthRange.contains(1920) && maxSupportedResW < 1920) {
                                    maxSupportedResW = 1920;
                                } else if (maxSupportedResW < 1280) {
                                    maxSupportedResW = 1280;
                                }
                            }
                        }
                    } catch (Exception e) {
                        LimeLog.warning("Failed to inspect HEVC decoder capabilities: " + e.getMessage());
                    }
                }

                LimeLog.info("Maximum resolution slot: "+maxSupportedResW);

                if (maxSupportedResW != 0) {
                    if (maxSupportedResW < 3840) {
                        // 4K is unsupported
                        removeValue(PreferenceConfiguration.RESOLUTION_PREF_STRING, PreferenceConfiguration.RES_4K, new Runnable() {
                            @Override
                            public void run() {
                                SharedPreferences prefs = PreferenceManager.getDefaultSharedPreferences(SettingsFragment.this.getActivity());
                                setValue(PreferenceConfiguration.RESOLUTION_PREF_STRING, PreferenceConfiguration.RES_1440P);
                                resetBitrateToDefault(prefs, null, null);
                            }
                        });
                    }
                    if (maxSupportedResW < 2560) {
                        // 1440p is unsupported
                        removeValue(PreferenceConfiguration.RESOLUTION_PREF_STRING, PreferenceConfiguration.RES_1440P, new Runnable() {
                            @Override
                            public void run() {
                                SharedPreferences prefs = PreferenceManager.getDefaultSharedPreferences(SettingsFragment.this.getActivity());
                                setValue(PreferenceConfiguration.RESOLUTION_PREF_STRING, PreferenceConfiguration.RES_1080P);
                                resetBitrateToDefault(prefs, null, null);
                            }
                        });
                    }
                    if (maxSupportedResW < 1920) {
                        // 1080p is unsupported
                        removeValue(PreferenceConfiguration.RESOLUTION_PREF_STRING, PreferenceConfiguration.RES_1080P, new Runnable() {
                            @Override
                            public void run() {
                                SharedPreferences prefs = PreferenceManager.getDefaultSharedPreferences(SettingsFragment.this.getActivity());
                                setValue(PreferenceConfiguration.RESOLUTION_PREF_STRING, PreferenceConfiguration.RES_720P);
                                resetBitrateToDefault(prefs, null, null);
                            }
                        });
                    }
                    // Never remove 720p
                }
            }
            else if (display != null) {
                // We can get the true metrics via the getRealMetrics() function (unlike the lies
                // that getWidth() and getHeight() tell to us).
                DisplayMetrics metrics = new DisplayMetrics();
                display.getRealMetrics(metrics);
                int width = Math.max(metrics.widthPixels, metrics.heightPixels);
                int height = Math.min(metrics.widthPixels, metrics.heightPixels);
                addNativeResolutionEntries(width, height, false);
            }

            // SideLantern keeps 30/60/90/120 FPS selectable regardless of local display refresh rate
            addNativeFrameRateEntry(maxSupportedFps);

            // Android L introduces the drop duplicate behavior of releaseOutputBuffer()
            // that the unlock FPS option relies on to not massively increase latency.
            Preference unlockFpsPref = findPreference(PreferenceConfiguration.UNLOCK_FPS_STRING);
            if (unlockFpsPref != null) {
                unlockFpsPref.setOnPreferenceChangeListener(new Preference.OnPreferenceChangeListener() {
                    @Override
                    public boolean onPreferenceChange(Preference preference, Object newValue) {
                        // HACK: We need to let the preference change succeed before reinitializing to ensure
                        // it's reflected in the new layout.
                        final Handler h = new Handler();
                        h.postDelayed(new Runnable() {
                            @Override
                            public void run() {
                                // Ensure the activity is still open when this timeout expires
                                StreamSettings settingsActivity = (StreamSettings) SettingsFragment.this.getActivity();
                                if (settingsActivity != null) {
                                    settingsActivity.reloadSettings();
                                }
                            }
                        }, 500);

                        // Allow the original preference change to take place
                        return true;
                    }
                });
            }

            // Remove HDR preference for devices below Nougat
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
                LimeLog.info("Excluding HDR toggle based on OS");
                removePreferenceByKey(screen, "checkbox_enable_hdr");
            }
            else {
                Display.HdrCapabilities hdrCaps = display != null ? display.getHdrCapabilities() : null;

                // We must now ensure our display is compatible with HDR10
                boolean foundHdr10 = false;
                if (hdrCaps != null && hdrCaps.getSupportedHdrTypes() != null) {
                    // getHdrCapabilities() returns null on Lenovo Lenovo Mirage Solo (vega), Android 8.0
                    for (int hdrType : hdrCaps.getSupportedHdrTypes()) {
                        if (hdrType == Display.HdrCapabilities.HDR_TYPE_HDR10) {
                            foundHdr10 = true;
                            break;
                        }
                    }
                }

                if (!foundHdr10) {
                    LimeLog.info("Excluding HDR toggle based on display capabilities");
                    removePreferenceByKey(screen, "checkbox_enable_hdr");
                }
                else if (PreferenceConfiguration.isShieldAtvFirmwareWithBrokenHdr()) {
                    LimeLog.info("Disabling HDR toggle on old broken SHIELD TV firmware");
                    CheckBoxPreference hdrPref = (CheckBoxPreference) findPreference("checkbox_enable_hdr");
                    if (hdrPref != null) {
                        hdrPref.setEnabled(false);
                        hdrPref.setChecked(false);
                        hdrPref.setSummary("Update the firmware on your Android TV to enable HDR");
                    }
                }
            }

            // Add a listener to the FPS and resolution preference
            // so the bitrate can be auto-adjusted
            Preference resPref = findPreference(PreferenceConfiguration.RESOLUTION_PREF_STRING);
            if (resPref != null) {
                resPref.setOnPreferenceChangeListener(new Preference.OnPreferenceChangeListener() {
                    @Override
                    public boolean onPreferenceChange(Preference preference, Object newValue) {
                        SharedPreferences prefs = PreferenceManager.getDefaultSharedPreferences(SettingsFragment.this.getActivity());
                        String valueStr = (String) newValue;

                        // Detect if this value is the native resolution option
                        CharSequence[] values = ((ListPreference)preference).getEntryValues();
                        boolean isNativeRes = true;
                        for (int i = 0; i < values.length; i++) {
                            // Look for a match prior to the start of the native resolution entries
                            if (valueStr.equals(values[i].toString()) && i < nativeResolutionStartIndex) {
                                isNativeRes = false;
                                break;
                            }
                        }

                        // If this is native resolution, show the warning dialog
                        if (isNativeRes) {
                            Dialog.displayDialog(getActivity(),
                                    getResources().getString(R.string.title_native_res_dialog),
                                    getResources().getString(R.string.text_native_res_dialog),
                                    false);
                        }

                        // Write the new bitrate value
                        resetBitrateToDefault(prefs, valueStr, null);

                        // Allow the original preference change to take place
                        return true;
                    }
                });
            }
            Preference fpsPref = findPreference(PreferenceConfiguration.FPS_PREF_STRING);
            if (fpsPref != null) {
                fpsPref.setOnPreferenceChangeListener(new Preference.OnPreferenceChangeListener() {
                    @Override
                    public boolean onPreferenceChange(Preference preference, Object newValue) {
                        SharedPreferences prefs = PreferenceManager.getDefaultSharedPreferences(SettingsFragment.this.getActivity());
                        String valueStr = (String) newValue;

                        // If this is native frame rate, show the warning dialog
                        CharSequence[] values = ((ListPreference)preference).getEntryValues();
                        if (nativeFramerateShown && values[values.length - 1].toString().equals(newValue.toString())) {
                            Dialog.displayDialog(getActivity(),
                                    getResources().getString(R.string.title_native_fps_dialog),
                                    getResources().getString(R.string.text_native_res_dialog),
                                    false);
                        }

                        // Write the new bitrate value
                        resetBitrateToDefault(prefs, null, valueStr);

                        // Allow the original preference change to take place
                        return true;
                    }
                });
            }
        }
    }
}
