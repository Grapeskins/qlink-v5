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
