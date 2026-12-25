package com.wildsoft.wildwebcam;

import android.graphics.SurfaceTexture;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.os.Build;
import android.util.Range;
import android.util.Size;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** Probe the regular Camera2 recording path, not high-speed-only or still capture modes. */
final class CameraOptions {
    record Output(VideoProfile profile, Size preview, Range<Integer> ae, String codec, int bitrate) {}
    private record Encoder(String name, boolean hardware, MediaCodecInfo.VideoCapabilities caps) {}
    final String id;
    final boolean front;
    final CameraCharacteristics info;
    private final Map<VideoProfile, Output> outputs = new LinkedHashMap<>();

    private CameraOptions(String id, boolean front, CameraCharacteristics info) {
        this.id = id;
        this.front = front;
        this.info = info;
    }

    List<VideoProfile> profiles() { return new ArrayList<>(outputs.keySet()); }
    Output output(VideoProfile profile) { return outputs.get(profile); }
    String preference() { return "source_profile_" + id; }

    // Some HALs advertise individual streams but reject the *combination* on session creation.
    boolean removeUnsupported(VideoProfile profile) {
        if (outputs.size() <= 1) return false;
        return outputs.remove(profile) != null;
    }

    static CameraOptions[] discover(CameraManager manager) throws CameraAccessException {
        List<Encoder> encoders = encoders();
        CameraOptions[] lenses = new CameraOptions[2];
        for (String id : manager.getCameraIdList()) {
            CameraCharacteristics info = manager.getCameraCharacteristics(id);
            Integer facing = info.get(CameraCharacteristics.LENS_FACING);
            if (facing == null || facing == CameraCharacteristics.LENS_FACING_EXTERNAL) continue;
            boolean front = facing == CameraCharacteristics.LENS_FACING_FRONT;
            int index = front ? 1 : 0;
            if (lenses[index] != null) continue;
            CameraOptions camera = new CameraOptions(id, front, info);
            camera.probe(encoders);
            if (!camera.outputs.isEmpty()) lenses[index] = camera;
        }
        return lenses;
    }

    private static List<Encoder> encoders() {
        List<Encoder> result = new ArrayList<>();
        for (MediaCodecInfo codec : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
            if (!codec.isEncoder() || !Arrays.asList(codec.getSupportedTypes()).contains(MediaFormat.MIMETYPE_VIDEO_AVC)) continue;
            try {
                MediaCodecInfo.CodecCapabilities caps = codec.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC);
                boolean surface = false;
                for (int color : caps.colorFormats) {
                    if (color == MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface) surface = true;
                }
                if (!surface) continue;
                boolean hardware = Build.VERSION.SDK_INT >= 29 ? codec.isHardwareAccelerated()
                        : !codec.getName().startsWith("OMX.google.") && !codec.getName().startsWith("c2.android.");
                result.add(new Encoder(codec.getName(), hardware, caps.getVideoCapabilities()));
            } catch (IllegalArgumentException ignored) {
                // Skip a vendor codec with incomplete advertised capabilities.
            }
        }
        result.sort(Comparator.comparing(Encoder::hardware).reversed());
        return result;
    }

    private void probe(List<Encoder> encoders) {
        StreamConfigurationMap map = info.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
        if (map == null) return;
        Size[] sizes = map.getOutputSizes(MediaCodec.class);
        Size[] previews = map.getOutputSizes(SurfaceTexture.class);
        Range<Integer>[] ranges = info.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES);
        if (sizes == null || previews == null || ranges == null) return;
        Arrays.sort(sizes, Comparator.comparingInt(Size::getHeight).thenComparingInt(Size::getWidth));
        // Offer widescreen sources first. Older camera HALs may only have 4:3 or unusual sizes.
        probeSizes(encoders, map, sizes, previews, ranges, true);
        if (outputs.isEmpty()) probeSizes(encoders, map, sizes, previews, ranges, false);
    }

    private void probeSizes(List<Encoder> encoders, StreamConfigurationMap map, Size[] sizes, Size[] previews,
                            Range<Integer>[] ranges, boolean wideOnly) {
        for (Size size : sizes) {
            int w = size.getWidth(), h = size.getHeight();
            if (w < h || w > 3840 || h > 2160) continue;
            if (wideOnly && (h < 360 || Math.abs(w / (double) h - 16.0 / 9.0) > 0.02)) continue;
            long nanos = duration(map, MediaCodec.class, size);
            // Exact AE endpoints are native targets. From API 29, the input Surface can also
            // cap a supported variable AE range before encoding (e.g. 24 within 15–30).
            for (int fps = 1; fps <= 60; fps++) {
                if (!VideoProfile.supportsDuration(fps, nanos)) continue;
                Range<Integer> ae = chooseRate(ranges, fps);
                if (ae == null) continue;
                Size preview = choosePreview(map, size, previews, fps);
                if (preview == null) continue;
                VideoProfile profile = new VideoProfile(w, h, fps);
                for (Encoder encoder : encoders) {
                    if (!encoder.hardware && (h > 1080 || fps > 30)) continue;
                    if (!encoder.caps.areSizeAndRateSupported(w, h, fps)) continue;
                    int bitrate = encoder.caps.getBitrateRange().clamp(profile.bitrate());
                    outputs.put(profile, new Output(profile, preview, ae, encoder.name, bitrate));
                    break;
                }
                if (outputs.size() == 128) return;
            }
        }
    }

    private static Size choosePreview(StreamConfigurationMap map, Size size, Size[] previews, int fps) {
        // Keep a separate, bounded viewfinder surface for UHD recording. Combining two
        // maximum-size streams is not guaranteed on most Camera2 hardware levels.
        Size best = null;
        for (Size preview : previews) {
            if (preview.getWidth() > Math.min(1280, size.getWidth())) continue;
            double aspect = preview.getWidth() / (double) preview.getHeight();
            if (Math.abs(aspect - size.getWidth() / (double) size.getHeight()) > 0.02) continue;
            if (!VideoProfile.supportsDuration(fps, duration(map, SurfaceTexture.class, preview))) continue;
            if (best == null || preview.getWidth() > best.getWidth()) best = preview;
        }
        if (best != null) return best;
        if (!Arrays.asList(previews).contains(size)) return null;
        return VideoProfile.supportsDuration(fps, duration(map, SurfaceTexture.class, size)) ? size : null;
    }

    private static long duration(StreamConfigurationMap map, Class<?> surface, Size size) {
        try {
            return map.getOutputMinFrameDuration(surface, size);
        } catch (IllegalArgumentException ignored) {
            return 0; // Legacy HALs may omit minimum frame durations.
        }
    }

    private static Range<Integer> chooseRate(Range<Integer>[] ranges, int fps) {
        Range<Integer> best = null;
        for (Range<Integer> range : ranges) {
            if (!range.contains(fps) || range.getUpper() > 60) continue;
            if (range.getUpper() != fps && (Build.VERSION.SDK_INT < 29 ||
                    !(fps == 15 || fps == 24 || fps == 25 || fps == 30 || fps == 50))) continue;
            if (best == null || range.getUpper() < best.getUpper()
                    || (range.getUpper().equals(best.getUpper()) && range.getLower() > best.getLower())) {
                best = range;
            }
        }
        return best;
    }
}
