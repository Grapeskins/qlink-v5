package com.limelight;

import android.view.InputDevice;
import android.view.KeyEvent;

import com.limelight.binding.input.ControllerHandler;
import com.limelight.binding.input.ControllerHandler.SidebarComboLatch;
import com.limelight.nvstream.input.ControllerPacket;
import com.limelight.ui.TvFocusHelper;
import com.limelight.ui.TvFocusHelper.TvKeyAction;

import org.junit.Test;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

public class GamepadSidebarComboTest {

    private static final int MODE_AND_START =
            ControllerPacket.SPECIAL_BUTTON_FLAG | ControllerPacket.PLAY_FLAG;
    private static final int OLD_START_SELECT =
            ControllerPacket.PLAY_FLAG | ControllerPacket.BACK_FLAG;
    private static final int QUIT_COMBO =
            ControllerPacket.PLAY_FLAG | ControllerPacket.BACK_FLAG
                    | ControllerPacket.LB_FLAG | ControllerPacket.RB_FLAG;

    @Test
    public void modeAndStartComboActivates() {
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(MODE_AND_START));
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(MODE_AND_START, 0));
    }

    @Test
    public void modeAloneStartAloneAndOldComboDoNotActivate() {
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(0));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(ControllerPacket.SPECIAL_BUTTON_FLAG));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(ControllerPacket.PLAY_FLAG));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(ControllerPacket.BACK_FLAG));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(OLD_START_SELECT));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                OLD_START_SELECT | ControllerPacket.LB_FLAG));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                OLD_START_SELECT | ControllerPacket.RB_FLAG));
    }

    @Test
    public void emulatedSpecialDoesNotActivateSidebarCombo() {
        // Without a physical Mode button, Start+Select (or Start+RB) emits SPECIAL_BUTTON_FLAG
        // with EMULATING_SPECIAL and clears PLAY_FLAG.
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                ControllerPacket.SPECIAL_BUTTON_FLAG, ControllerHandler.EMULATING_SPECIAL));
        // Even if PLAY_FLAG is also present (e.g. repeated Start event or split device),
        // EMULATING_SPECIAL must block the sidebar shortcut combo.
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                MODE_AND_START, ControllerHandler.EMULATING_SPECIAL));

        SidebarComboLatch latch = new SidebarComboLatch();
        assertFalse(latch.update(MODE_AND_START, ControllerHandler.EMULATING_SPECIAL, false));
        assertFalse(latch.isLatched());

        // Physical Mode + Start (EMULATING_SPECIAL clear) still fires.
        assertTrue(latch.update(MODE_AND_START, 0, false));
        assertTrue(latch.isLatched());
    }

    @Test
    public void extraButtonsIncludingSingleBumperOrSelectStillActivate() {
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                MODE_AND_START | ControllerPacket.A_FLAG));
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                MODE_AND_START | ControllerPacket.BACK_FLAG));
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                MODE_AND_START | ControllerPacket.LB_FLAG));
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                MODE_AND_START | ControllerPacket.RB_FLAG));
    }

    @Test
    public void quitComboTakesPrecedenceOverSidebarCombo() {
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(QUIT_COMBO));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                QUIT_COMBO | ControllerPacket.SPECIAL_BUTTON_FLAG));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                QUIT_COMBO | ControllerPacket.SPECIAL_BUTTON_FLAG | ControllerPacket.A_FLAG));
    }

    @Test
    public void latchActivatesInBothPressOrdersAndSimultaneously() {
        // Mode-first
        SidebarComboLatch modeFirst = new SidebarComboLatch();
        assertFalse(modeFirst.update(ControllerPacket.SPECIAL_BUTTON_FLAG, false));
        assertFalse(modeFirst.isLatched());
        assertTrue(modeFirst.update(MODE_AND_START, false));
        assertTrue(modeFirst.isLatched());

        // Start-first
        SidebarComboLatch startFirst = new SidebarComboLatch();
        assertFalse(startFirst.update(ControllerPacket.PLAY_FLAG, false));
        assertFalse(startFirst.isLatched());
        assertTrue(startFirst.update(MODE_AND_START, false));
        assertTrue(startFirst.isLatched());

        // Simultaneous (e.g. USB report setting both flags in one frame)
        SidebarComboLatch simultaneous = new SidebarComboLatch();
        assertTrue(simultaneous.update(MODE_AND_START, false));
        assertTrue(simultaneous.isLatched());
    }

    @Test
    public void latchIsEdgeTriggeredAndDoesNotSpamWhileHeld() {
        SidebarComboLatch latch = new SidebarComboLatch();

        assertFalse(latch.isLatched());
        assertTrue(latch.update(MODE_AND_START, false));
        assertTrue(latch.isLatched());

        assertFalse(latch.update(MODE_AND_START, false));
        assertFalse(latch.update(MODE_AND_START | ControllerPacket.A_FLAG, false));
        assertFalse(latch.update(MODE_AND_START | ControllerPacket.BACK_FLAG, false));
        assertTrue(latch.isLatched());
    }

    @Test
    public void latchRearmsWhenEitherModeOrStartIsReleased() {
        SidebarComboLatch latch = new SidebarComboLatch();

        // Release Start
        assertTrue(latch.update(MODE_AND_START, false));
        assertFalse(latch.update(ControllerPacket.SPECIAL_BUTTON_FLAG, false));
        assertFalse(latch.isLatched());
        assertTrue(latch.update(MODE_AND_START, false));

        // Release Mode
        assertFalse(latch.update(ControllerPacket.PLAY_FLAG, false));
        assertFalse(latch.isLatched());
        assertTrue(latch.update(MODE_AND_START, false));
    }

    @Test
    public void latchResetRearmsAndPendingExitBlocksTrigger() {
        SidebarComboLatch latch = new SidebarComboLatch();

        assertTrue(latch.update(MODE_AND_START, false));
        latch.reset();
        assertFalse(latch.isLatched());

        // While quit combo exit is pending, Mode+Start must not fire.
        assertFalse(latch.update(MODE_AND_START, true));
        assertFalse(latch.isLatched());

        // Quit combo with Mode held does not latch or fire either.
        assertFalse(latch.update(QUIT_COMBO | ControllerPacket.SPECIAL_BUTTON_FLAG, false));
        assertFalse(latch.isLatched());

        // Once exit is not pending and Mode+Start are held, it fires once.
        assertTrue(latch.update(MODE_AND_START, false));
        assertTrue(latch.isLatched());
    }

    @Test
    public void startUpMouseEmulationGuardBlocksZeroedStartDownTimeAndSuppressedRelease() {
        long start = 1_000L;
        long afterThreshold = 2_000L;

        // Normal long press toggles mouse emulation.
        assertTrue(ControllerHandler.shouldToggleMouseEmulationOnStartUp(
                false, ControllerPacket.PLAY_FLAG, start, afterThreshold, true));

        // Zeroed startDownTime (after clearInputState()) must NEVER toggle even for huge eventTime.
        assertFalse(ControllerHandler.shouldToggleMouseEmulationOnStartUp(
                false, ControllerPacket.PLAY_FLAG, 0L, 100_000L, true));

        // Suppressed release (after sidebar combo) must NOT toggle.
        assertFalse(ControllerHandler.shouldToggleMouseEmulationOnStartUp(
                true, ControllerPacket.PLAY_FLAG, start, afterThreshold, true));

        // Missing PLAY_FLAG, short press, or disabled preference must NOT toggle.
        assertFalse(ControllerHandler.shouldToggleMouseEmulationOnStartUp(
                false, 0, start, afterThreshold, true));
        assertFalse(ControllerHandler.shouldToggleMouseEmulationOnStartUp(
                false, ControllerPacket.PLAY_FLAG, start, start + 750L, true));
        assertFalse(ControllerHandler.shouldToggleMouseEmulationOnStartUp(
                false, ControllerPacket.PLAY_FLAG, start, afterThreshold, false));
    }

    @Test
    public void latchDoesNotReTriggerAfterResetWhileBlockedThenReArms() {
        SidebarComboLatch latch = new SidebarComboLatch();
        assertTrue(latch.update(MODE_AND_START, false));
        assertTrue(latch.isLatched());

        // Simulates clearInputState() on overlay open/dismiss resetting latch.
        latch.reset();
        assertFalse(latch.isLatched());

        // Next full press triggers once again.
        assertTrue(latch.update(MODE_AND_START, false));
        assertTrue(latch.isLatched());
    }

    @Test
    public void physicalGamepadModeAndStartButtonsReachControllerHandlerOnBothTvAndNonTv() {
        for (boolean isTv : new boolean[]{true, false}) {
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_MODE, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_MODE, KeyEvent.ACTION_UP, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_START, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_START, KeyEvent.ACTION_UP, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_MENU, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_SELECT, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
        }
    }
}
