package com.limelight;

import android.graphics.Color;
import android.view.InputDevice;
import android.view.KeyEvent;

import com.limelight.preferences.StreamSettings;
import com.limelight.ui.SideLanternTheme;
import com.limelight.ui.StreamSidebarOverlay;
import com.limelight.ui.TvFocusHelper;
import com.limelight.ui.TvFocusHelper.NonTouchSeekBarCommitter;
import com.limelight.ui.TvFocusHelper.TvKeyAction;

import org.junit.Test;
import org.w3c.dom.Document;
import org.w3c.dom.Element;
import org.w3c.dom.NodeList;

import java.io.File;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

import javax.xml.parsers.DocumentBuilderFactory;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

public class TvNavigationPolicyTest {

    // -------------------------------------------------------------------------
    // 1. Focus-key preservation & fallback selection across rebuilds
    // -------------------------------------------------------------------------

    @Test
    public void resolveFocusKeyPreservesPreviousFocusWhenStillAvailable() {
        List<String> available = Arrays.asList("btn:remote", "pill:all", "host:a", "host:b");
        List<String> fallback = Arrays.asList("host:a", "btn:remote");

        assertEquals("host:b", TvFocusHelper.resolveFocusKey("host:b", available, fallback));
        assertEquals("pill:all", TvFocusHelper.resolveFocusKey("pill:all", available, fallback));
    }

    @Test
    public void resolveFocusKeyFallsBackInPreferenceOrderWhenPreviousMissingOrNull() {
        List<String> available = Arrays.asList("btn:remote", "btn:more", "host:offline-1", "btn:add_empty");
        List<String> fallback = Arrays.asList("host:online-1", "host:offline-1", "btn:add_empty", "btn:remote");

        assertEquals("host:offline-1", TvFocusHelper.resolveFocusKey(null, available, fallback));
        assertEquals("host:offline-1", TvFocusHelper.resolveFocusKey("host:gone", available, fallback));

        List<String> emptyHosts = Arrays.asList("btn:remote", "btn:more", "btn:add_empty");
        assertEquals("btn:add_empty", TvFocusHelper.resolveFocusKey("host:gone", emptyHosts, fallback));
    }

    @Test
    public void resolveFocusKeyFallsBackToFirstAvailableOrNull() {
        List<String> available = Arrays.asList("btn:back", "btn:settings");
        List<String> fallback = Arrays.asList("hero:desktop", "feat:files");

        assertEquals("btn:back", TvFocusHelper.resolveFocusKey("app:99", available, fallback));
        assertNull(TvFocusHelper.resolveFocusKey("hero:desktop", Collections.emptyList(), fallback));
        assertNull(TvFocusHelper.resolveFocusKey("hero:desktop", null, fallback));
    }

    // -------------------------------------------------------------------------
    // 2. In-stream TV remote Back/Menu & sidebar key routing policy
    // -------------------------------------------------------------------------

    @Test
    public void tvRemoteBackAndMenuOpenSidebarWhenClosed() {
        assertEquals(TvKeyAction.OPEN_SIDEBAR, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_DOWN, 0,
                InputDevice.SOURCE_KEYBOARD, false, false, false, false, false));
        assertEquals(TvKeyAction.CONSUME_NOOP, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_DOWN, 1,
                InputDevice.SOURCE_KEYBOARD, false, false, false, false, false));
        assertEquals(TvKeyAction.CONSUME_NOOP, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_UP, 0,
                InputDevice.SOURCE_KEYBOARD, false, false, false, false, false));

        assertEquals(TvKeyAction.OPEN_SIDEBAR, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_MENU, KeyEvent.ACTION_DOWN, 0,
                InputDevice.SOURCE_DPAD, false, false, false, false, false));
        assertEquals(TvKeyAction.CONSUME_NOOP, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_MENU, KeyEvent.ACTION_UP, 0,
                InputDevice.SOURCE_DPAD, false, false, false, false, false));
    }

    @Test
    public void sidebarOpenRoutesBackAndMenuToDismissAndDpadToUi() {
        for (boolean isTv : new boolean[]{true, false}) {
            assertEquals(TvKeyAction.DISMISS_SIDEBAR, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_KEYBOARD, false, true, false, false, false));
            assertEquals(TvKeyAction.CONSUME_NOOP, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_DOWN, 2,
                    InputDevice.SOURCE_KEYBOARD, false, true, false, false, false));
            assertEquals(TvKeyAction.CONSUME_NOOP, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_UP, 0,
                    InputDevice.SOURCE_KEYBOARD, false, true, false, false, false));
            assertEquals(TvKeyAction.DISMISS_SIDEBAR, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_MENU, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_DPAD, false, true, false, false, false));

            // D-pad / OK / Enter must stay in Android UI focus navigation and never hit the PC
            assertEquals(TvKeyAction.PASSTHROUGH_TO_UI, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_DPAD_DOWN, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_DPAD, false, true, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_UI, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_DPAD, false, true, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_UI, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_ENTER, KeyEvent.ACTION_UP, 0,
                    InputDevice.SOURCE_KEYBOARD, true, true, false, false, false));
        }
    }

    @Test
    public void gamepadButtonBDismissesOpenSidebarAndNeverOpensClosedSidebar() {
        for (boolean isTv : new boolean[]{true, false}) {
            // While sidebar is open, BUTTON_B directly dismisses on initial down and consumes repeats/up
            assertEquals(TvKeyAction.DISMISS_SIDEBAR, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_B, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, true, false, false, false));
            assertEquals(TvKeyAction.CONSUME_NOOP, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_B, KeyEvent.ACTION_DOWN, 1,
                    InputDevice.SOURCE_GAMEPAD, true, true, false, false, false));
            assertEquals(TvKeyAction.CONSUME_NOOP, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_B, KeyEvent.ACTION_UP, 0,
                    InputDevice.SOURCE_GAMEPAD, true, true, false, false, false));

            // While sidebar is closed, BUTTON_B always passes through to the stream (never opens sidebar)
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_B, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_B, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_KEYBOARD, false, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_B, KeyEvent.ACTION_UP, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
        }
    }

    @Test
    public void mouseSyntheticBackAndPhysicalGamepadStayPassedToStream() {
        // USB/BT mouse right-click synthetic BACK must stay untouched
        assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_DOWN, 0,
                InputDevice.SOURCE_MOUSE, false, false, false, false, false));
        assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_DOWN, 0,
                InputDevice.SOURCE_MOUSE_RELATIVE, false, false, false, false, false));

        // Physical gamepads retain Select/Start & Select+Start+LB+RB quit combos
        assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_DOWN, 0,
                InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
        assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_MENU, KeyEvent.ACTION_DOWN, 0,
                InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));

        // Non-TV devices keep existing behavior when sidebar is closed
        assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                false, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_DOWN, 0,
                InputDevice.SOURCE_KEYBOARD, false, false, false, false, false));
    }

    @Test
    public void resumeOverlayAndSoftKeyboardTakePrecedenceOverOpeningSidebarOnTv() {
        assertEquals(TvKeyAction.EXIT_STREAM_FROM_RESUME_OVERLAY, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_DOWN, 0,
                InputDevice.SOURCE_DPAD, false, false, true, false, false));
        assertEquals(TvKeyAction.CONSUME_NOOP, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_UP, 0,
                InputDevice.SOURCE_DPAD, false, false, true, false, false));
        assertEquals(TvKeyAction.PASSTHROUGH_TO_UI, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_DPAD_RIGHT, KeyEvent.ACTION_DOWN, 0,
                InputDevice.SOURCE_DPAD, false, false, true, false, false));

        // Soft keyboard visible: BACK dismisses keyboard via UI instead of opening sidebar
        assertEquals(TvKeyAction.PASSTHROUGH_TO_UI, TvFocusHelper.resolveTvInStreamKeyAction(
                true, KeyEvent.KEYCODE_BACK, KeyEvent.ACTION_DOWN, 0,
                InputDevice.SOURCE_KEYBOARD, false, false, false, true, false));
    }

    // -------------------------------------------------------------------------
    // 3. Non-touch (D-pad) SeekBar debounced commit logic
    // -------------------------------------------------------------------------

    @Test
    public void dpadSeekBarStepsDebounceAndCommitFinalValueOnce() {
        FakeScheduler scheduler = new FakeScheduler();
        List<String> events = new ArrayList<>();
        NonTouchSeekBarCommitter committer = new NonTouchSeekBarCommitter(
                scheduler,
                TvFocusHelper.BITRATE_DPAD_COMMIT_DEBOUNCE_MS,
                new NonTouchSeekBarCommitter.Listener() {
                    @Override
                    public void onInteractionStarted() {
                        events.add("START");
                    }

                    @Override
                    public void onCommitValue(int value) {
                        events.add("COMMIT:" + value);
                    }
                });

        // Programmatic updates do nothing
        committer.onProgressChanged(20000, false);
        assertFalse(committer.isInteractionActive());
        assertTrue(events.isEmpty());

        // Rapid D-pad steps reset the debounce timer and fire START only once
        committer.onProgressChanged(25000, true);
        assertTrue(committer.isInteractionActive());
        assertEquals(Collections.singletonList("START"), events);
        assertEquals(TvFocusHelper.BITRATE_DPAD_COMMIT_DEBOUNCE_MS, scheduler.lastDelayMs);

        committer.onProgressChanged(30000, true);
        committer.onProgressChanged(35000, true);
        assertEquals(Collections.singletonList("START"), events);
        assertTrue(committer.isInteractionActive());

        // Debounce fires once with the final value
        scheduler.firePending();
        assertFalse(committer.isInteractionActive());
        assertEquals(Arrays.asList("START", "COMMIT:35000"), events);
    }

    @Test
    public void cancelAbortsPendingDpadSeekBarCommitAndTouchCommitsImmediately() {
        FakeScheduler scheduler = new FakeScheduler();
        List<String> events = new ArrayList<>();
        NonTouchSeekBarCommitter committer = new NonTouchSeekBarCommitter(
                scheduler,
                350L,
                new NonTouchSeekBarCommitter.Listener() {
                    @Override
                    public void onInteractionStarted() {
                        events.add("START");
                    }

                    @Override
                    public void onCommitValue(int value) {
                        events.add("COMMIT:" + value);
                    }
                });

        // Cancel on dismiss drops pending commit
        committer.onProgressChanged(40000, true);
        assertTrue(committer.isInteractionActive());
        committer.cancel();
        assertFalse(committer.isInteractionActive());
        assertNull(scheduler.pending);
        assertEquals(Collections.singletonList("START"), events);

        // Touch drag commits immediately on stop without scheduling debounce
        events.clear();
        committer.onTouchStart();
        assertTrue(committer.isTouchTracking());
        committer.onProgressChanged(50000, true);
        assertNull("Touch drag must not schedule non-touch debounce", scheduler.pending);
        committer.onTouchStop(60000);
        assertFalse(committer.isInteractionActive());
        assertEquals(Arrays.asList("START", "COMMIT:60000"), events);
    }

    // -------------------------------------------------------------------------
    // 4. Streamlined single-column TV sidebar presets & default focus
    // -------------------------------------------------------------------------

    @Test
    public void tvSidebarUsesSimplifiedResolutionPresetsWhilePhoneKeepsAllSix() {
        String[] tvLabels = StreamSidebarOverlay.getResolutionLabels(true);
        int[][] tvPresets = StreamSidebarOverlay.getResolutionPresets(true);
        assertArrayEquals(new String[]{"720p", "1080p", "1440p", "4K"}, tvLabels);
        assertEquals(4, tvPresets.length);
        assertArrayEquals(new int[]{1280, 720}, tvPresets[0]);
        assertArrayEquals(new int[]{3840, 2160}, tvPresets[3]);

        String[] phoneLabels = StreamSidebarOverlay.getResolutionLabels(false);
        int[][] phonePresets = StreamSidebarOverlay.getResolutionPresets(false);
        assertArrayEquals(new String[]{"360p", "480p", "720p", "1080p", "1440p", "4K"}, phoneLabels);
        assertEquals(6, phonePresets.length);
        assertArrayEquals(new int[]{640, 360}, phonePresets[0]);
        assertArrayEquals(new int[]{854, 480}, phonePresets[1]);

        assertTrue("TV panel width should be compact single-column (360-380dp)",
                StreamSidebarOverlay.TV_PANEL_WIDTH_DP >= 360
                        && StreamSidebarOverlay.TV_PANEL_WIDTH_DP <= 380);
    }

    @Test
    public void tvSidebarDefaultsInitialFocusToExitStream() {
        // On TV, Back -> OK always lands on Exit Stream regardless of available video controls
        assertEquals("sidebar:exit",
                StreamSidebarOverlay.resolveInitialFocusKey(true, false, true, false, true));
        assertEquals("sidebar:exit",
                StreamSidebarOverlay.resolveInitialFocusKey(true, false, false, false, true));
        assertEquals("sidebar:exit",
                StreamSidebarOverlay.resolveInitialFocusKey(true, true, true, false, true));

        // On non-TV, initial focus still prefers the active content controls
        assertEquals("sidebar:res:first",
                StreamSidebarOverlay.resolveInitialFocusKey(false, false, true, true, true));
        assertEquals("sidebar:touch:first",
                StreamSidebarOverlay.resolveInitialFocusKey(false, false, false, true, true));
        assertEquals("sc:first",
                StreamSidebarOverlay.resolveInitialFocusKey(false, true, true, true, true));
    }

    @Test
    public void focusBorderColorUsesHighContrastOnAccentFilledChips() {
        assertEquals(SideLanternTheme.ACCENT_PINE_DARK,
                TvFocusHelper.resolveFocusBorderColor(true, false));
        assertEquals(SideLanternTheme.ACCENT_PINE_LIGHT,
                TvFocusHelper.resolveFocusBorderColor(false, false));

        // Selected accent chips must never use the same pine accent as their border
        assertEquals(Color.WHITE,
                TvFocusHelper.resolveFocusBorderColor(true, true));
        assertEquals(TvFocusHelper.HIGH_CONTRAST_BORDER_LIGHT,
                TvFocusHelper.resolveFocusBorderColor(false, true));
        assertFalse(TvFocusHelper.resolveFocusBorderColor(true, true) == SideLanternTheme.ACCENT_PINE_DARK);
        assertFalse(TvFocusHelper.resolveFocusBorderColor(false, true) == SideLanternTheme.ACCENT_PINE_LIGHT);
    }

    @Test
    public void initialHeroFocusPromotionRunsOnceWhenAvailableUnlessUserMovedFocus() {
        // Before apps finish loading: do not promote yet
        assertFalse(TvFocusHelper.shouldPromoteInitialFocus(true, false, false, false));

        // Once hero becomes available on TV and user hasn't moved D-pad: promote to hero:desktop
        assertTrue(TvFocusHelper.shouldPromoteInitialFocus(true, true, false, false));

        // After promotion already completed: preserve whatever the user focuses next
        assertFalse(TvFocusHelper.shouldPromoteInitialFocus(true, true, true, false));

        // If user moved D-pad before apps finished loading: never yank focus away
        assertFalse(TvFocusHelper.shouldPromoteInitialFocus(true, true, false, true));

        // Touch mode on phones: never force focus promotion
        assertFalse(TvFocusHelper.shouldPromoteInitialFocus(false, true, false, false));
    }

    // -------------------------------------------------------------------------
    // 5. StreamSettings preferences.xml dependency integrity on Android TV
    // -------------------------------------------------------------------------

    @Test
    public void streamSettingsPreferencesLeaveNoOrphanedDependenciesOnRealAndroidTv() throws Exception {
        File prefsFile = new File("src/main/res/xml/preferences.xml");
        if (!prefsFile.isFile()) {
            prefsFile = new File("app/src/main/res/xml/preferences.xml");
        }
        assertTrue("preferences.xml must exist for dependency verification", prefsFile.isFile());

        DocumentBuilderFactory factory = DocumentBuilderFactory.newInstance();
        factory.setNamespaceAware(true);
        Document doc = factory.newDocumentBuilder().parse(prefsFile);
        final String androidNs = "http://schemas.android.com/apk/res/android";

        Set<String> allKeys = new HashSet<>();
        Map<String, String> dependencyByKey = new HashMap<>();

        NodeList elements = doc.getElementsByTagName("*");
        for (int i = 0; i < elements.getLength(); i++) {
            Element el = (Element) elements.item(i);
            String key = el.getAttributeNS(androidNs, "key");
            String dep = el.getAttributeNS(androidNs, "dependency");
            if (key != null && !key.isEmpty()) {
                allKeys.add(key);
            }
            if (dep != null && !dep.isEmpty()) {
                assertFalse("Preference <" + el.getTagName() + "> with android:dependency=\"" + dep
                        + "\" must declare an explicit android:key so StreamSettings can remove it cleanly",
                        key == null || key.isEmpty());
                dependencyByKey.put(key, dep);
            }
        }

        // Every declared dependency must exist in preferences.xml
        for (Map.Entry<String, String> entry : dependencyByKey.entrySet()) {
            assertTrue("Missing dependency target " + entry.getValue() + " for " + entry.getKey(),
                    allKeys.contains(entry.getValue()));
        }

        // Simulate a real Android TV (no touchscreen, no vibrator, no USB host, no accel/gyro, no PiP, no HDR)
        Set<String> tvRemoved = new HashSet<>(StreamSettings.NON_TOUCHSCREEN_REMOVED_KEYS);
        tvRemoved.add("checkbox_vibrate_fallback");
        tvRemoved.add("seekbar_vibrate_fallback_strength");
        tvRemoved.add("checkbox_vibrate_osc");
        tvRemoved.add("checkbox_usb_bind_all");
        tvRemoved.add("checkbox_usb_driver");
        tvRemoved.add("checkbox_gamepad_motion_fallback");
        tvRemoved.add("checkbox_enable_pip");
        tvRemoved.add("checkbox_enable_hdr");

        assertTrue("NON_TOUCHSCREEN_REMOVED_KEYS must remove delete_osc_layout (ConfirmDeleteOscPreference)",
                StreamSettings.NON_TOUCHSCREEN_REMOVED_KEYS.contains("delete_osc_layout"));

        Set<String> remainingKeys = new HashSet<>(allKeys);
        remainingKeys.removeAll(tvRemoved);

        for (String remainingKey : remainingKeys) {
            String dep = dependencyByKey.get(remainingKey);
            if (dep != null) {
                assertTrue("Orphaned preference dependency on Android TV: " + remainingKey
                        + " depends on removed key " + dep, remainingKeys.contains(dep));
            }
        }
    }

    private static final class FakeScheduler implements NonTouchSeekBarCommitter.Scheduler {
        Runnable pending;
        long lastDelayMs;

        @Override
        public void schedule(Runnable action, long delayMs) {
            this.pending = action;
            this.lastDelayMs = delayMs;
        }

        @Override
        public void cancel(Runnable action) {
            if (this.pending == action) {
                this.pending = null;
            }
        }

        void firePending() {
            Runnable r = pending;
            pending = null;
            if (r != null) {
                r.run();
            }
        }
    }
}
