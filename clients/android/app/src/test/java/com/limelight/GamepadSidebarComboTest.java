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

    private static final int SIDEBAR_COMBO =
            ControllerPacket.LB_FLAG | ControllerPacket.RB_FLAG
                    | ControllerPacket.PLAY_FLAG | ControllerPacket.BACK_FLAG;
    private static final int MODE_AND_START =
            ControllerPacket.SPECIAL_BUTTON_FLAG | ControllerPacket.PLAY_FLAG;

    @Test
    public void l1R1StartSelectComboActivates() {
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(SIDEBAR_COMBO));
    }

    @Test
    public void partialCombosAndModeStartDoNotActivate() {
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(0));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(MODE_AND_START));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(ControllerPacket.SPECIAL_BUTTON_FLAG));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                ControllerPacket.LB_FLAG | ControllerPacket.RB_FLAG | ControllerPacket.PLAY_FLAG));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                ControllerPacket.LB_FLAG | ControllerPacket.RB_FLAG | ControllerPacket.BACK_FLAG));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                ControllerPacket.LB_FLAG | ControllerPacket.PLAY_FLAG | ControllerPacket.BACK_FLAG));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                ControllerPacket.RB_FLAG | ControllerPacket.PLAY_FLAG | ControllerPacket.BACK_FLAG));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                ControllerPacket.PLAY_FLAG | ControllerPacket.BACK_FLAG));
    }

    @Test
    public void extraButtonsWithSidebarComboStillActivate() {
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                SIDEBAR_COMBO | ControllerPacket.A_FLAG));
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                SIDEBAR_COMBO | ControllerPacket.SPECIAL_BUTTON_FLAG));
    }

    @Test
    public void onScreenControllerUpdatesAreSkippedWhilePhysicalGamepadAndDefaultContextEvaluate() {
        assertTrue(ControllerHandler.shouldEvaluateSidebarShortcutCombo(false));
        assertFalse(ControllerHandler.shouldEvaluateSidebarShortcutCombo(true));
    }

    @Test
    public void latchIsEdgeTriggeredAndDoesNotSpamWhileHeld() {
        SidebarComboLatch latch = new SidebarComboLatch();

        assertFalse(latch.isLatched());
        assertFalse(latch.update(ControllerPacket.LB_FLAG | ControllerPacket.RB_FLAG | ControllerPacket.PLAY_FLAG));
        assertFalse(latch.isLatched());

        assertTrue(latch.update(SIDEBAR_COMBO));
        assertTrue(latch.isLatched());

        assertFalse(latch.update(SIDEBAR_COMBO));
        assertFalse(latch.update(SIDEBAR_COMBO | ControllerPacket.A_FLAG));
        assertTrue(latch.isLatched());
    }

    @Test
    public void latchRearmsWhenAnyComboButtonIsReleasedOrReset() {
        SidebarComboLatch latch = new SidebarComboLatch();

        assertTrue(latch.update(SIDEBAR_COMBO));
        assertFalse(latch.update(SIDEBAR_COMBO & ~ControllerPacket.LB_FLAG));
        assertFalse(latch.isLatched());
        assertTrue(latch.update(SIDEBAR_COMBO));

        assertFalse(latch.update(SIDEBAR_COMBO & ~ControllerPacket.RB_FLAG));
        assertFalse(latch.isLatched());
        assertTrue(latch.update(SIDEBAR_COMBO));

        assertFalse(latch.update(SIDEBAR_COMBO & ~ControllerPacket.PLAY_FLAG));
        assertFalse(latch.isLatched());
        assertTrue(latch.update(SIDEBAR_COMBO));

        assertFalse(latch.update(SIDEBAR_COMBO & ~ControllerPacket.BACK_FLAG));
        assertFalse(latch.isLatched());
        assertTrue(latch.update(SIDEBAR_COMBO));

        // Simulates clearInputState() on overlay open/dismiss resetting latch.
        latch.reset();
        assertFalse(latch.isLatched());
        assertTrue(latch.update(SIDEBAR_COMBO));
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
    public void emulatedSpecialFromStartSelectFirstStillTriggersWhenL1R1Added() {
        int inputWithBumpers = ControllerPacket.SPECIAL_BUTTON_FLAG
                | ControllerPacket.LB_FLAG | ControllerPacket.RB_FLAG;
        int effective = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                inputWithBumpers, true, ControllerHandler.EMULATING_SPECIAL);
        assertEquals(SIDEBAR_COMBO, effective);
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(effective));

        SidebarComboLatch latch = new SidebarComboLatch();
        assertTrue(latch.update(effective));
        assertTrue(latch.isLatched());

        // Partial emulated combo (missing RB or missing LB) must NOT trigger.
        int missingRb = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                ControllerPacket.SPECIAL_BUTTON_FLAG | ControllerPacket.LB_FLAG,
                true, ControllerHandler.EMULATING_SPECIAL);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(missingRb));
        int missingLb = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                ControllerPacket.SPECIAL_BUTTON_FLAG | ControllerPacket.RB_FLAG,
                true, ControllerHandler.EMULATING_SPECIAL);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(missingLb));

        // Without physical Select, EMULATING_SPECIAL came from Start+RB and must NOT promote.
        int noSelect = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                inputWithBumpers, false, ControllerHandler.EMULATING_SPECIAL);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(noSelect));

        // Real physical Mode button (EMULATING_SPECIAL unset) must NOT promote.
        int physicalMode = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                inputWithBumpers, true, 0);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(physicalMode));
    }

    @Test
    public void emulatedTouchpadFromSelectL1FirstStillTriggersWhenR1StartAdded() {
        int inputWithR1Start = ControllerPacket.TOUCHPAD_FLAG
                | ControllerPacket.RB_FLAG | ControllerPacket.PLAY_FLAG;
        int effective = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                inputWithR1Start, true, ControllerHandler.EMULATING_TOUCHPAD);
        assertEquals(SIDEBAR_COMBO, effective);
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(effective));

        // Partial emulated combo (missing RB or missing PLAY) must NOT trigger.
        int missingRb = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                ControllerPacket.TOUCHPAD_FLAG | ControllerPacket.PLAY_FLAG,
                true, ControllerHandler.EMULATING_TOUCHPAD);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(missingRb));
        int missingStart = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                ControllerPacket.TOUCHPAD_FLAG | ControllerPacket.RB_FLAG,
                true, ControllerHandler.EMULATING_TOUCHPAD);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(missingStart));

        // Real physical Touchpad click (EMULATING_TOUCHPAD unset) must NOT promote.
        int physicalTouchpad = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                inputWithR1Start, true, 0);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(physicalTouchpad));
    }

    @Test
    public void emulatedSelectOnFirstPressBeforeSelectSeenStillTriggersOnceSelectAndR1Held() {
        int inputWithBackAndRb = ControllerPacket.BACK_FLAG | ControllerPacket.RB_FLAG;

        // Before physical Select is seen (hasSelect == false), Start+L1+R1 is only 3 buttons.
        int beforeSelect = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                inputWithBackAndRb, false, ControllerHandler.EMULATING_SELECT);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(beforeSelect));

        // Once physical Select is pressed (hasSelect == true) with R1+BACK still held, all 4 are active.
        int afterSelect = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                inputWithBackAndRb, true, ControllerHandler.EMULATING_SELECT);
        assertEquals(SIDEBAR_COMBO, afterSelect);
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(afterSelect));

        // Missing RB must NOT trigger even when hasSelect == true.
        int missingRb = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                ControllerPacket.BACK_FLAG, true, ControllerHandler.EMULATING_SELECT);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(missingRb));
    }

    @Test
    public void physicalGamepadComboButtonsReachControllerHandlerOnBothTvAndNonTv() {
        for (boolean isTv : new boolean[]{true, false}) {
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_L1, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_R1, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_START, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_SELECT, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
        }
    }
}
