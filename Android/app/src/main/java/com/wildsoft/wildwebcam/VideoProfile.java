package com.wildsoft.wildwebcam;

import java.nio.ByteBuffer;
import java.util.Comparator;
import java.util.HashSet;
import java.util.List;

/** The source camera's native landscape dimensions, not the Mac's output canvas. */
record VideoProfile(int width, int height, int fps) {
    VideoProfile {
        if (width < height || width > 3840 || height <= 0 || height > 2160 || fps < 1 || fps > 60) {
            throw new IllegalArgumentException("Invalid camera profile");
        }
    }

    String resolution() { return width + " × " + height; }
    String key() { return width + "x" + height + "@" + fps; }

    int bitrate() {
        // About 4 Mbps at 720p30, scaling with frame area and temporal complexity.
        double bits = 4_000_000 * Math.pow(width * height / (1280.0 * 720), 0.82)
                * Math.pow(fps / 30.0, 0.65);
        return Math.max(700_000, Math.min(48_000_000, (int) bits));
    }

    static boolean supportsDuration(int fps, long nanos) {
        // Camera2 may round 1/30 s up to 33,333,334 ns, or report a nominal 29.97 fps.
        return nanos <= 0 || nanos * (double) fps <= 1_002_000_000;
    }

    static VideoProfile preferred(List<VideoProfile> modes, String saved) {
        for (VideoProfile mode : modes) if (mode.key().equals(saved)) return mode;
        return modes.stream().min(Comparator.comparingInt((VideoProfile p) -> Math.abs(p.height - 720))
                .thenComparingInt(p -> Math.abs(p.width - 1280))
                .thenComparingInt(p -> Math.abs(p.fps - 30))).orElseThrow(IllegalStateException::new);
    }

    VideoProfile closest(List<VideoProfile> modes, String resolution) {
        return modes.stream().filter(mode -> mode.resolution().equals(resolution))
                .min(Comparator.comparingInt((VideoProfile p) -> Math.abs(p.fps - fps))
                        .thenComparingInt(VideoProfile::fps)).orElse(this);
    }

    static byte[] snapshot(boolean front, List<VideoProfile> modes, VideoProfile active, boolean failed) {
        int index = modes.indexOf(active);
        if (modes.size() > 128 || index < 0 || new HashSet<>(modes).size() != modes.size()) {
            throw new IllegalArgumentException("Invalid profile list");
        }
        ByteBuffer out = ByteBuffer.allocate(5 + 5 * modes.size());
        out.put((byte) 0x80).put((byte) (front ? 1 : 0)).put((byte) (failed ? 1 : 0))
                .put((byte) modes.size()).put((byte) index);
        for (VideoProfile mode : modes) {
            out.putShort((short) mode.width).putShort((short) mode.height).put((byte) mode.fps);
        }
        return out.array();
    }

    static VideoProfile requested(byte[] command, boolean front, List<VideoProfile> modes) {
        if (command.length != 7 || command[0] != (byte) 0x81 || command[1] != (front ? 1 : 0)) return null;
        ByteBuffer in = ByteBuffer.wrap(command);
        int width = Short.toUnsignedInt(in.getShort(2)), height = Short.toUnsignedInt(in.getShort(4));
        int fps = Byte.toUnsignedInt(command[6]);
        for (VideoProfile mode : modes) {
            if (mode.width == width && mode.height == height && mode.fps == fps) return mode;
        }
        return null;
    }
}
