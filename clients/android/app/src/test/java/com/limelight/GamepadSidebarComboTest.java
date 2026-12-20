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

    private static final int START_AND_SELECT =
            ControllerPacket.PLAY_FLAG | ControllerPacket.BACK_FLAG;
    private static final int QUIT_COMBO =
            ControllerPacket.PLAY_FLAG | ControllerPacket.BACK_FLAG
                    | ControllerPacket.LB_FLAG | ControllerPacket.RB_FLAG;
    private static final byte FULL_TRIGGER = (byte) 0xFF;
    private static final byte THRESHOLD_TRIGGER = (byte) 128;
    private static final byte BELOW_THRESHOLD_TRIGGER = (byte) 127;

    @Test
    public void exactDigitalComboActivates() {
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT, FULL_TRIGGER, FULL_TRIGGER));
    }

    @Test
    public void analogTriggerThresholdIsExactUnsigned128() {
        // Signed byte (byte)128 == -128 in Java; must be treated as unsigned 128 (>= 128).
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT, THRESHOLD_TRIGGER, THRESHOLD_TRIGGER));
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT, (byte) 200, (byte) 254));
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT, THRESHOLD_TRIGGER, FULL_TRIGGER));
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT, FULL_TRIGGER, THRESHOLD_TRIGGER));

        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT, BELOW_THRESHOLD_TRIGGER, BELOW_THRESHOLD_TRIGGER));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT, BELOW_THRESHOLD_TRIGGER, FULL_TRIGGER));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT, FULL_TRIGGER, BELOW_THRESHOLD_TRIGGER));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT, (byte) 0, FULL_TRIGGER));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT, FULL_TRIGGER, (byte) 0));
    }

    @Test
    public void missingStartOrSelectDoesNotActivate() {
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                0, FULL_TRIGGER, FULL_TRIGGER));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                ControllerPacket.PLAY_FLAG, FULL_TRIGGER, FULL_TRIGGER));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                ControllerPacket.BACK_FLAG, FULL_TRIGGER, FULL_TRIGGER));
    }

    @Test
    public void extraButtonsIncludingSingleBumperStillActivate() {
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT | ControllerPacket.A_FLAG, FULL_TRIGGER, FULL_TRIGGER));
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT | ControllerPacket.LB_FLAG, FULL_TRIGGER, FULL_TRIGGER));
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                START_AND_SELECT | ControllerPacket.RB_FLAG, FULL_TRIGGER, FULL_TRIGGER));
    }

    @Test
    public void quitComboTakesPrecedenceOverSidebarCombo() {
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                QUIT_COMBO, (byte) 0, (byte) 0));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                QUIT_COMBO, FULL_TRIGGER, FULL_TRIGGER));
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                QUIT_COMBO | ControllerPacket.A_FLAG, FULL_TRIGGER, FULL_TRIGGER));
    }

    @Test
    public void latchIsEdgeTriggeredAndDoesNotSpamWhileHeld() {
        SidebarComboLatch latch = new SidebarComboLatch();

        assertFalse(latch.isLatched());
        assertTrue(latch.update(START_AND_SELECT, FULL_TRIGGER, FULL_TRIGGER, false));
        assertTrue(latch.isLatched());

        // Holding all four buttons (or jittering analog values >= 128) must not re-fire.
        assertFalse(latch.update(START_AND_SELECT, FULL_TRIGGER, FULL_TRIGGER, false));
        assertFalse(latch.update(START_AND_SELECT, (byte) 210, THRESHOLD_TRIGGER, false));
        assertFalse(latch.update(START_AND_SELECT | ControllerPacket.A_FLAG, FULL_TRIGGER, FULL_TRIGGER, false));
        assertTrue(latch.isLatched());
    }

    @Test
    public void latchRearmsWhenAnySingleComboInputIsReleased() {
        SidebarComboLatch latch = new SidebarComboLatch();

        // Release Start
        assertTrue(latch.update(START_AND_SELECT, FULL_TRIGGER, FULL_TRIGGER, false));
        assertFalse(latch.update(ControllerPacket.BACK_FLAG, FULL_TRIGGER, FULL_TRIGGER, false));
        assertFalse(latch.isLatched());
        assertTrue(latch.update(START_AND_SELECT, FULL_TRIGGER, FULL_TRIGGER, false));

        // Release Select
        assertFalse(latch.update(ControllerPacket.PLAY_FLAG, FULL_TRIGGER, FULL_TRIGGER, false));
        assertFalse(latch.isLatched());
        assertTrue(latch.update(START_AND_SELECT, FULL_TRIGGER, FULL_TRIGGER, false));

        // Drop L2 below threshold
        assertFalse(latch.update(START_AND_SELECT, BELOW_THRESHOLD_TRIGGER, FULL_TRIGGER, false));
        assertFalse(latch.isLatched());
        assertTrue(latch.update(START_AND_SELECT, THRESHOLD_TRIGGER, FULL_TRIGGER, false));

        // Drop R2 below threshold
        assertFalse(latch.update(START_AND_SELECT, FULL_TRIGGER, BELOW_THRESHOLD_TRIGGER, false));
        assertFalse(latch.isLatched());
        assertTrue(latch.update(START_AND_SELECT, FULL_TRIGGER, THRESHOLD_TRIGGER, false));
    }

    @Test
    public void latchResetRearmsAndPendingExitBlocksTrigger() {
        SidebarComboLatch latch = new SidebarComboLatch();

        assertTrue(latch.update(START_AND_SELECT, FULL_TRIGGER, FULL_TRIGGER, false));
        latch.reset();
        assertFalse(latch.isLatched());

        // While quit combo exit is pending, even lifting LB/RB while holding Start+Select+L2+R2 must not fire.
        assertFalse(latch.update(START_AND_SELECT, FULL_TRIGGER, FULL_TRIGGER, true));
        assertFalse(latch.isLatched());

        // Quit combo with triggers held does not latch or fire either.
        assertFalse(latch.update(QUIT_COMBO, FULL_TRIGGER, FULL_TRIGGER, false));
        assertFalse(latch.isLatched());

        // Once exit is not pending and only the 4 sidebar inputs are held, it fires once.
        assertTrue(latch.update(START_AND_SELECT, FULL_TRIGGER, FULL_TRIGGER, false));
        assertTrue(latch.isLatched());
    }

    @Test
    public void emulatedSpecialFromStartSelectPromotesForSidebarComboOnlyWhenTriggersMeetThreshold() {
        int promotedSpecial = ControllerPacket.SPECIAL_BUTTON_FLAG;

        // Without Mode button, Start+Select becomes SPECIAL_BUTTON_FLAG + EMULATING_SPECIAL.
        int effective = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                promotedSpecial, true, ControllerHandler.EMULATING_SPECIAL,
                THRESHOLD_TRIGGER, THRESHOLD_TRIGGER);
        assertEquals(START_AND_SELECT, effective);
        assertTrue(ControllerHandler.isSidebarShortcutComboActive(
                effective, THRESHOLD_TRIGGER, THRESHOLD_TRIGGER));

        // Works end-to-end with the edge-triggered latch: fires once, stays latched while held.
        SidebarComboLatch latch = new SidebarComboLatch();
        assertTrue(latch.update(effective, FULL_TRIGGER, FULL_TRIGGER, false));
        assertFalse(latch.update(effective, FULL_TRIGGER, FULL_TRIGGER, false));
        assertTrue(latch.isLatched());

        // Below threshold must NOT promote (keeps Start+Select special-button behavior intact).
        int belowThreshold = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                promotedSpecial, true, ControllerHandler.EMULATING_SPECIAL,
                BELOW_THRESHOLD_TRIGGER, FULL_TRIGGER);
        assertEquals(promotedSpecial, belowThreshold);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                belowThreshold, BELOW_THRESHOLD_TRIGGER, FULL_TRIGGER));

        // Physical Mode/Home button (EMULATING_SPECIAL not set) must NOT promote.
        int realMode = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                promotedSpecial, true, 0, FULL_TRIGGER, FULL_TRIGGER);
        assertEquals(promotedSpecial, realMode);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                realMode, FULL_TRIGGER, FULL_TRIGGER));

        // Without physical Select button, EMULATING_SPECIAL came from Start+RB, not Start+Select.
        int noSelect = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                promotedSpecial, false, ControllerHandler.EMULATING_SPECIAL,
                FULL_TRIGGER, FULL_TRIGGER);
        assertEquals(promotedSpecial, noSelect);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                noSelect, FULL_TRIGGER, FULL_TRIGGER));

        // If LB+RB are also held with promoted Start+Select, quit combo still takes precedence.
        int promotedWithBumpers = ControllerHandler.resolveEffectiveInputMapForSidebarCombo(
                promotedSpecial | ControllerPacket.LB_FLAG | ControllerPacket.RB_FLAG,
                true, ControllerHandler.EMULATING_SPECIAL, FULL_TRIGGER, FULL_TRIGGER);
        assertFalse(ControllerHandler.isSidebarShortcutComboActive(
                promotedWithBumpers, FULL_TRIGGER, FULL_TRIGGER));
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
        assertTrue(latch.update(START_AND_SELECT, FULL_TRIGGER, FULL_TRIGGER, false));
        assertTrue(latch.isLatched());

        // Simulates clearInputState() on overlay open/dismiss resetting latch.
        latch.reset();
        assertFalse(latch.isLatched());

        // Next full press triggers once again.
        assertTrue(latch.update(START_AND_SELECT, FULL_TRIGGER, FULL_TRIGGER, false));
        assertTrue(latch.isLatched());
    }

    @Test
    public void physicalGamepadButtonsReachControllerHandlerOnBothTvAndNonTv() {
        for (boolean isTv : new boolean[]{true, false}) {
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_START, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_SELECT, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_L2, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
            assertEquals(TvKeyAction.PASSTHROUGH_TO_STREAM, TvFocusHelper.resolveTvInStreamKeyAction(
                    isTv, KeyEvent.KEYCODE_BUTTON_R2, KeyEvent.ACTION_DOWN, 0,
                    InputDevice.SOURCE_GAMEPAD, true, false, false, false, false));
        }
    }
}
