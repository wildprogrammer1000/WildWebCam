package com.wildsoft.wildwebcam;

import android.annotation.SuppressLint;
import android.graphics.Matrix;
import android.graphics.Rect;
import android.graphics.SurfaceTexture;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.os.Build;
import android.os.Handler;
import android.util.Range;
import android.util.Size;
import android.view.Surface;
import android.view.TextureView;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.Arrays;
import java.util.List;
import java.util.function.Consumer;

/** One camera generation, confined to the camera handler. Encoding begins only on approval. */
final class CameraFeed {
    private final CameraManager manager;
    private final Handler handler;
    private final TextureView view;
    private final boolean front;
    private final Sender.Session peer;
    private final Runnable onReady;
    private final Consumer<Boolean> onFailure;
    private final CameraOptions camera;
    private final CameraOptions.Output output;
    private final byte[] snapshot;
    private final int stream;
    private boolean started;
    private final Runnable startupTimeout = () -> { if (!started) fail(true); };
    private final Avc avc = new Avc();
    private CameraDevice device;
    private CameraCaptureSession session;
    private Surface preview;
    private Surface input;
    private MediaCodec encoder;
    private volatile boolean closed;
    private volatile Size size;
    private volatile int sensorRotation;
    private volatile CameraMath.Pose pose;
    private volatile float zoom, minZoom = 1f, maxZoom = 1f;
    private boolean supportsRatio;
    private Rect activeArray;
    private CaptureRequest.Builder request;
    private final Runnable applyZoom = this::submitRequest;

    CameraFeed(CameraManager manager, Handler handler, TextureView view, CameraOptions camera,
               CameraOptions.Output output, boolean mirrored, float zoom, Sender.Session peer,
               boolean failed, Runnable onReady, Consumer<Boolean> onFailure) {
        this.manager = manager;
        this.handler = handler;
        this.view = view;
        this.camera = camera;
        this.output = output;
        this.front = camera.front;
        this.stream = peer == null ? 0 : peer.resetStream();
        this.snapshot = peer == null ? null
                : VideoProfile.snapshot(front, camera.profiles(), output.profile(), failed);
        this.onReady = onReady;
        this.pose = new CameraMath.Pose(view.getDisplay().getRotation(), mirrored);
        this.zoom = zoom;
        this.peer = peer;
        this.onFailure = onFailure;
    }

    @SuppressLint("MissingPermission") // Activity checks CAMERA immediately before opening.
    void open(SurfaceTexture texture) {
        handler.post(() -> {
            if (closed) return;
            try {
                CameraCharacteristics info = camera.info;
                sensorRotation = info.get(CameraCharacteristics.SENSOR_ORIENTATION) / 90;
                size = output.preview();
                readZoomLimits(info);
                view.post(this::updateTransform);
                texture.setDefaultBufferSize(size.getWidth(), size.getHeight());
                preview = new Surface(texture);
                if (peer != null) {
                    try {
                        prepareEncoder();
                    } catch (IOException | RuntimeException error) {
                        fail(true);
                        return;
                    }
                }
                handler.postDelayed(startupTimeout, 5000);
                manager.openCamera(camera.id, new CameraDevice.StateCallback() {
                    @Override public void onOpened(CameraDevice opened) {
                        if (closed) {
                            opened.close();
                            return;
                        }
                        device = opened;
                        configure(info);
                    }

                    @Override public void onDisconnected(CameraDevice disconnected) {
                        disconnected.close();
                        fail(false);
                    }

                    @Override public void onError(CameraDevice failed, int error) {
                        failed.close();
                        fail(false);
                    }
                }, handler);
            } catch (CameraAccessException | RuntimeException e) {
                fail(false);
            }
        });
    }

    void updateTransform(boolean mirrored) {
        if (closed || view.getDisplay() == null) return;
        CameraMath.Pose next = new CameraMath.Pose(view.getDisplay().getRotation(), mirrored);
        Size buffer = size;
        int w = view.getWidth(), h = view.getHeight();
        if (buffer == null || w == 0 || h == 0) {
            pose = next;
            return;
        }
        CameraMath.Transform transform = next.preview(buffer.getWidth(), buffer.getHeight(),
                sensorRotation, w, h, front);
        Matrix matrix = new Matrix();
        matrix.setScale(transform.scaleX(), transform.scaleY(), w / 2f, h / 2f);
        matrix.postRotate(transform.degrees(), w / 2f, h / 2f);
        if (transform.flipX()) matrix.postScale(-1f, 1f, w / 2f, h / 2f);
        view.setTransform(matrix);
        // Publish one consistent rotation/mirror snapshot to the codec thread.
        pose = next;
    }

    void updateTransform() {
        updateTransform(pose.mirrored());
    }

    private void readZoomLimits(CameraCharacteristics info) {
        Range<Float> ratios = Build.VERSION.SDK_INT >= 30
                ? info.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE) : null;
        supportsRatio = ratios != null;
        if (supportsRatio) {
            minZoom = ratios.getLower();
            maxZoom = ratios.getUpper();
        } else {
            activeArray = info.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE);
            Float max = info.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM);
            maxZoom = activeArray == null || max == null ? 1f : max;
        }
        zoom = CameraMath.limit(zoom, minZoom, maxZoom);
    }

    float scaleZoom(float factor) {
        if (closed) return zoom;
        zoom = CameraMath.limit(zoom * factor, minZoom, maxZoom);
        // Collapse bursts of gesture callbacks while the camera handler is busy.
        handler.removeCallbacks(applyZoom);
        handler.post(applyZoom);
        return zoom;
    }

    // The same request targets the TextureView and MediaCodec input, never a preview-only zoom.
    private void submitRequest() {
        if (closed || session == null) return;
        try {
            float ratio = zoom;
            if (Build.VERSION.SDK_INT >= 30 && supportsRatio) {
                request.set(CaptureRequest.CONTROL_ZOOM_RATIO, ratio);
            } else if (activeArray != null && maxZoom > 1f) {
                Rect area = new Rect(activeArray);
                area.inset(CameraMath.cropInset(area.width(), ratio), CameraMath.cropInset(area.height(), ratio));
                request.set(CaptureRequest.SCALER_CROP_REGION, area);
            }
            session.setRepeatingRequest(request.build(), null, handler);
        } catch (CameraAccessException | RuntimeException error) {
            fail(true);
        }
    }

    @SuppressWarnings("deprecation")
    private void configure(CameraCharacteristics info) {
        try {
            List<Surface> surfaces = input == null ? Arrays.asList(preview) : Arrays.asList(preview, input);
            request = device.createCaptureRequest(input == null
                    ? CameraDevice.TEMPLATE_PREVIEW : CameraDevice.TEMPLATE_RECORD);
            for (Surface surface : surfaces) request.addTarget(surface);
            // Camera2 compatibility auto-rotation would duplicate our display and RC03 transforms.
            if (Build.VERSION.SDK_INT >= 31) {
                int[] modes = info.get(CameraCharacteristics.SCALER_AVAILABLE_ROTATE_AND_CROP_MODES);
                if (modes != null) {
                    for (int mode : modes) {
                        if (mode == CaptureRequest.SCALER_ROTATE_AND_CROP_NONE) {
                            request.set(CaptureRequest.SCALER_ROTATE_AND_CROP, mode);
                            break;
                        }
                    }
                }
            }
            request.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, output.ae());
            device.createCaptureSession(surfaces, new CameraCaptureSession.StateCallback() {
                @Override public void onConfigured(CameraCaptureSession configured) {
                    if (closed) {
                        configured.close();
                        return;
                    }
                    session = configured;
                    submitRequest();
                    if (!closed && peer == null) ready();
                }

                @Override public void onConfigureFailed(CameraCaptureSession failed) {
                    fail(true);
                }
            }, handler);
        } catch (CameraAccessException | RuntimeException e) {
            fail(true);
        }
    }

    private void prepareEncoder() throws IOException {
        VideoProfile profile = output.profile();
        MediaFormat format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC,
                profile.width(), profile.height());
        format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
        format.setInteger(MediaFormat.KEY_BIT_RATE, output.bitrate());
        format.setInteger(MediaFormat.KEY_FRAME_RATE, profile.fps());
        format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1);
        if (Build.VERSION.SDK_INT >= 29) {
            format.setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0);
            if (output.ae().getUpper() > profile.fps()) {
                format.setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, profile.fps());
            }
        } else {
            format.setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileBaseline);
        }
        encoder = MediaCodec.createByCodecName(output.codec());
        encoder.setCallback(new MediaCodec.Callback() {
            @Override public void onInputBufferAvailable(MediaCodec codec, int index) {}

            @Override public void onOutputBufferAvailable(MediaCodec codec, int index, MediaCodec.BufferInfo info) {
                if (closed) return;
                try {
                    ByteBuffer buffer = codec.getOutputBuffer(index);
                    if (buffer != null && info.size > 0) {
                        buffer.position(info.offset);
                        buffer.limit(info.offset + info.size);
                        consume(buffer);
                    }
                    codec.releaseOutputBuffer(index, false);
                } catch (RuntimeException error) {
                    fail(true);
                }
            }

            @Override public void onOutputFormatChanged(MediaCodec codec, MediaFormat format) {
                if (closed) return;
                for (String key : new String[]{"csd-0", "csd-1"}) {
                    ByteBuffer parameter = format.getByteBuffer(key);
                    if (parameter != null) consume(parameter.duplicate());
                }
            }

            @Override public void onError(MediaCodec codec, MediaCodec.CodecException error) {
                fail(true);
            }
        }, handler);
        encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
        input = encoder.createInputSurface();
        encoder.start();
    }

    private void consume(ByteBuffer buffer) {
        byte[] raw = new byte[buffer.remaining()];
        buffer.get(raw);
        CameraMath.Pose current = pose;
        Avc.Frame frame = avc.consume(raw, current.wireTurns(sensorRotation, front), current.mirrored());
        if (frame == null || closed) return;
        if (!started) {
            if (!frame.key()) return;
            // Do not report a requested mode as active until the new codec has produced an IDR.
            peer.beginStream(stream, snapshot);
            ready();
        }
        peer.offer(stream, frame);
    }

    private void ready() {
        started = true;
        handler.removeCallbacks(startupTimeout);
        view.post(onReady);
    }

    private void fail(boolean profileFailure) {
        if (closed) return;
        close();
        view.post(() -> onFailure.accept(profileFailure));
    }

    synchronized void close() {
        if (closed) return;
        closed = true;
        handler.removeCallbacks(startupTimeout);
        handler.removeCallbacks(applyZoom);
        handler.post(() -> {
            if (session != null) session.close();
            if (device != null) device.close();
            if (encoder != null) encoder.release();
            if (input != null) input.release();
            if (preview != null) preview.release();
        });
    }
}
