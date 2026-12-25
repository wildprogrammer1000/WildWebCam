package com.wildsoft.wildwebcam;

import static org.junit.Assert.*;

import org.junit.Test;

public final class CameraMathTest {
    @Test public void portraitAndLandscapeFillWithoutStretching() {
        CameraMath.Transform portrait = new CameraMath.Pose(0, false).preview(1280, 720, 1, 1080, 2400, false);
        assertEquals(1.25f, portrait.scaleX(), 0.0001f);
        assertEquals(1f, portrait.scaleY(), 0.0001f);
        CameraMath.Transform landscape = new CameraMath.Pose(1, false).preview(1280, 720, 1, 2400, 1080, false);
        assertEquals(-90, landscape.degrees());
        assertEquals(1350f, landscape.scaleX() * 2400, 0.0001f);
        assertEquals(2400f, landscape.scaleY() * 1080, 0.0001f);
    }

    @Test public void previewCompensatesForFrontCameraWithoutChangingWireMirror() {
        for (boolean front : new boolean[]{false, true}) {
            for (boolean mirror : new boolean[]{false, true}) {
                for (int turn = -3; turn < 4; turn++) {
                    CameraMath.Transform t = new CameraMath.Pose(turn & 3, mirror).preview(1280, 720, 3, 1080, 2400, front);
                    assertEquals(mirror, front ^ t.flipX());
                    Avc.Frame frame = new Avc().consume(new byte[]{0, 0, 0, 2, 65, 1}, turn, mirror);
                    assertEquals((turn & 3) | (mirror ? 4 : 0), frame.bytes()[0]);
                }
            }
        }
    }

    @Test public void allFourDeviceRotationsKeepPreviewAndWireUpright() {
        // Common rear (90°) and front (270°) sensors and a landscape-native 0° sensor.
        int[] rear = {1, 0, 3, 2}, front = {3, 0, 1, 2}, landscapeNative = {0, 3, 2, 1};
        Avc codec = new Avc();
        for (int display : new int[]{0, 1, 3, 2, 0, 2, 3, 1}) {
            CameraMath.Pose pose = new CameraMath.Pose(display, true);
            assertEquals(rear[display], pose.wireTurns(1, false));
            assertEquals(front[display], pose.wireTurns(3, true));
            assertEquals(landscapeNative[display], pose.wireTurns(0, false));
            for (boolean selfie : new boolean[]{false, true}) {
                int sensor = selfie ? 3 : 1;
                int w = (display & 1) == 0 ? 1080 : 2400;
                int h = (display & 1) == 0 ? 2400 : 1080;
                CameraMath.Transform preview = pose.preview(1280, 720, sensor, w, h, selfie);
                assertEquals(-90 * display, preview.degrees());
                assertEquals(!selfie, preview.flipX());
                assertEquals(1350f, w * preview.scaleX(), 0.001f);
                assertEquals(2400f, h * preview.scaleY(), 0.001f);
                Avc.Frame frame = codec.consume(new byte[]{0, 0, 0, 2, 65, 1},
                        pose.wireTurns(sensor, selfie), pose.mirrored());
                assertEquals(4 | (selfie ? front : rear)[display], frame.bytes()[0]);
            }
        }
    }

    @Test public void zoomUsesAvailableRangeAndCenteredSensorInsets() {
        assertEquals(0.5f, CameraMath.limit(0.1f, 0.5f, 8f), 0f);
        assertEquals(8f, CameraMath.limit(16f, 0.5f, 8f), 0f);
        assertEquals(1f, CameraMath.limit(2f, 1f, 1f), 0f);
        assertEquals(0, CameraMath.cropInset(4000, 1f));
        assertEquals(1000, CameraMath.cropInset(4000, 2f));
        assertEquals(750, CameraMath.cropInset(3000, 2f));
        assertTrue(4000 - 2 * CameraMath.cropInset(4000, 3f) >= 4000f / 3f);
    }
}
