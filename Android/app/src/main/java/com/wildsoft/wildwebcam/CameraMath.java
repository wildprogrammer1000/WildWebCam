package com.wildsoft.wildwebcam;

/** Camera geometry shared by preview layout, gesture handling and capture requests. */
final class CameraMath {
    private CameraMath() {}

    record Transform(float scaleX, float scaleY, int degrees, boolean flipX) {}

    /** Display rotation in Surface quarter-turns. The flip is applied after rotation on both ends. */
    record Pose(int display, boolean mirrored) {
        int wireTurns(int sensor, boolean front) {
            // The front sensor faces the user, opposite to the rear sensor.
            return (sensor + (front ? display : -display)) & 3;
        }

        Transform preview(int width, int height, int sensor, int viewW, int viewH, boolean front) {
            float naturalW = sensor % 2 == 0 ? width : height;
            float naturalH = sensor % 2 == 0 ? height : width;
            float fill = display % 2 == 0 ? Math.max(viewW / naturalW, viewH / naturalH)
                    : Math.max(viewW / naturalH, viewH / naturalW);
            // TextureView already applies sensor rotation and front mirroring; MediaCodec does not.
            return new Transform(fill * naturalW / viewW, fill * naturalH / viewH,
                    -90 * display, front != mirrored);
        }
    }

    static float limit(float ratio, float min, float max) {
        return Math.max(min, Math.min(ratio, max));
    }

    static int cropInset(int dimension, float ratio) {
        // Symmetric crop rounded outwards: never request more than the supported maximum.
        return Math.max(0, (dimension - (int) Math.ceil(dimension / ratio)) / 2);
    }
}
