package com.wildsoft.wildwebcam;

import android.Manifest;
import android.app.Activity;
import android.app.Dialog;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.SurfaceTexture;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraManager;
import android.hardware.display.DisplayManager;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.provider.Settings;
import android.view.DisplayCutout;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.ScaleGestureDetector;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.TextureView;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.widget.FrameLayout;
import android.widget.ImageButton;
import android.widget.LinearLayout;
import android.widget.PopupMenu;
import android.widget.Toast;
import android.widget.ScrollView;
import android.widget.TextView;

import java.net.Inet4Address;
import java.util.Locale;
import java.util.List;

public final class MainActivity extends Activity implements TextureView.SurfaceTextureListener {
    private static final int MINT = 0xff55e9bd, MUTED = 0xffa6b3c3, INK = 0xff0c111b;
    private static final int PANEL = 0xff182332, WHITE = 0xfff5f8fc, RED = 0xffff8e94;
    private static final int MATCH = ViewGroup.LayoutParams.MATCH_PARENT, WRAP = ViewGroup.LayoutParams.WRAP_CONTENT;
    private static final String PAUSED = "paused", TRUSTED_MAC = "trusted_mac_x963";
    private SharedPreferences preferences;
    private boolean paused, mayApprove;
    private enum Mode { IDLE, STARTING, WAITING, PAIRING, LIVE, PERMISSION, CAMERA_ERROR, NETWORK_ERROR }
    private Mode mode = Mode.IDLE;
    private final HandlerThread cameraThread = new HandlerThread("WildWebCam-camera");
    private Handler cameraHandler;
    private static final int GLASS = 0x99000000;
    private TextureView view;
    private ImageButton swap, mirror;
    private TextView status, title, detail, number, primary, secondary, forget, zoomBadge;
    private LinearLayout pill;
    private View statusDot;
    private Dialog controls;
    private ScaleGestureDetector pinch;
    private boolean mirrored;
    private float zoom = 1f;
    private final Runnable fadeZoom = () -> zoomBadge.animate().alpha(0f).setDuration(180).start();
    private boolean resumed, front, hasBoth;
    private CameraFeed feed;
    private CameraOptions[] lenses;
    private CameraOptions camera;
    private VideoProfile profile;
    private boolean probing, ready;
    private LinearLayout videoSettings;
    private TextView settingsTitle, resolution, frameRate;
    private PopupMenu choices;
    private Sender server;
    private Sender.Session peer;
    private int generation;
    private int feedGeneration;
    private String ip;
    private ConnectivityManager networks;
    private Network wifi;
    private WifiAdvertisement advertisement;
    // A 180° flip can leave the configuration and the surface size unchanged.
    private final DisplayManager.DisplayListener rotation = new DisplayManager.DisplayListener() {
        @Override public void onDisplayAdded(int id) {}
        @Override public void onDisplayRemoved(int id) {}
        @Override public void onDisplayChanged(int id) {
            if (view.getDisplay() != null && view.getDisplay().getDisplayId() == id) {
                refreshOrientation();
            }
        }
    };
    private final ConnectivityManager.NetworkCallback wifiChanges = new ConnectivityManager.NetworkCallback() {
        @Override public void onLinkPropertiesChanged(Network network, LinkProperties properties) {
            runOnUiThread(() -> {
                wifi = network;
                if (advertisement != null) advertisement.setNetwork(network);
                ip = null;
                for (LinkAddress address : properties.getLinkAddresses()) {
                    if (address.getAddress() instanceof Inet4Address) {
                        ip = address.getAddress().getHostAddress();
                        break;
                    }
                }
                if (mode == Mode.WAITING || mode == Mode.LIVE) render();
            });
        }
        @Override public void onLost(Network network) {
            runOnUiThread(() -> {
                if (network.equals(wifi)) {
                    wifi = null;
                    if (advertisement != null) advertisement.setNetwork(null);
                    ip = null;
                    if (mode == Mode.WAITING || mode == Mode.LIVE) render();
                }
            });
        }
    };

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        preferences = getSharedPreferences("sharing", MODE_PRIVATE);
        paused = preferences.getBoolean(PAUSED, false);
        cameraThread.start();
        cameraHandler = new Handler(cameraThread.getLooper());
        createUi();
        getSystemService(DisplayManager.class).registerDisplayListener(rotation, null);
        networks = getSystemService(ConnectivityManager.class);
        networks.registerNetworkCallback(new NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), wifiChanges);
        if (!permitted()) requestPermissions(new String[]{Manifest.permission.CAMERA}, 1);
    }

    @Override protected void onResume() {
        super.onResume();
        resumed = true;
        activate();
    }

    private void activate() {
        if (!resumed || server != null) return;
        if (!permitted()) {
            change(Mode.PERMISSION);
            return;
        }
        if (lenses == null) {
            if (probing) return;
            probing = true;
            change(Mode.IDLE);
            CameraManager manager = getSystemService(CameraManager.class);
            cameraHandler.post(() -> {
                try {
                    CameraOptions[] available = CameraOptions.discover(manager);
                    runOnUiThread(() -> {
                        probing = false;
                        if (isDestroyed()) return;
                        if (available[0] == null && available[1] == null) {
                            if (resumed) change(Mode.CAMERA_ERROR);
                            return;
                        }
                        lenses = available;
                        hasBoth = lenses[0] != null && lenses[1] != null;
                        selectLens(lenses[0] == null);
                        activate();
                    });
                } catch (CameraAccessException | RuntimeException error) {
                    runOnUiThread(() -> {
                        probing = false;
                        if (resumed) change(Mode.CAMERA_ERROR);
                    });
                }
            });
            return;
        }
        change(Mode.IDLE);
        restartPreview();
    }

    @Override protected void onPause() {
        resumed = false;
        if (choices != null) choices.dismiss();
        controls.dismiss();
        clearZoomBadge();
        stopSharing();
        super.onPause();
    }

    @Override protected void onDestroy() {
        getSystemService(DisplayManager.class).unregisterDisplayListener(rotation);
        networks.unregisterNetworkCallback(wifiChanges);
        cameraThread.quitSafely();
        super.onDestroy();
    }

    @Override public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grants) {
        super.onRequestPermissionsResult(requestCode, permissions, grants);
        if (requestCode == 1) activate();
    }

    private boolean permitted() {
        return checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED;
    }

    private void selectLens(boolean selfie) {
        front = selfie;
        camera = lenses[front ? 1 : 0];
        profile = savedProfile();
        zoom = 1f;
    }

    private VideoProfile savedProfile() {
        return VideoProfile.preferred(camera.profiles(), preferences.getString(camera.preference(), null));
    }

    private void restartPreview() {
        restartPreview(false);
    }

    private void restartPreview(boolean restoring) {
        int token = ++feedGeneration;
        if (feed != null) feed.close();
        feed = null;
        ready = false;
        if (!resumed || !permitted() || !view.isAvailable() || camera == null || mode == Mode.CAMERA_ERROR) return;
        if (choices != null) choices.dismiss();
        renderSettings();
        feed = new CameraFeed(getSystemService(CameraManager.class), cameraHandler, view, camera,
                camera.output(profile), mirrored, zoom, mode == Mode.LIVE ? peer : null, restoring, () -> {
                    if (token != feedGeneration) return;
                    ready = true;
                    preferences.edit().putString(camera.preference(), profile.key()).apply();
                    renderSettings();
                    processCommands();
                }, profileFailure -> {
                    if (token != feedGeneration) return;
                    if (profileFailure && !restoring && camera.removeUnsupported(profile)) {
                        profile = savedProfile();
                        Toast.makeText(this, "이 기기에서 해당 설정을 사용할 수 없어 다른 설정으로 전환합니다.",
                                Toast.LENGTH_SHORT).show();
                        restartPreview(true);
                        return;
                    }
                    stopServer();
                    change(Mode.CAMERA_ERROR);
                });
        feed.updateTransform();
        feed.open(view.getSurfaceTexture());
        if (mode == Mode.IDLE) startSharing();
    }

    private void processCommands() {
        // A change is complete only on the first IDR. Queue further requests until then
        // so every authenticated command receives an ordered snapshot of the actual mode.
        while (mode == Mode.LIVE && ready && peer != null) {
            byte[] command = peer.nextCommand();
            if (command == null) return;
            List<VideoProfile> modes = camera.profiles();
            VideoProfile requested = VideoProfile.requested(command, front, modes);
            if (requested == null || requested.equals(profile)) {
                peer.snapshot(VideoProfile.snapshot(front, modes, profile, requested == null));
            } else {
                profile = requested;
                restartPreview();
            }
        }
    }

    @Override public void onSurfaceTextureAvailable(SurfaceTexture texture, int w, int h) {
        restartPreview();
    }
    @Override public void onSurfaceTextureSizeChanged(SurfaceTexture texture, int w, int h) {
        if (feed != null) feed.updateTransform();
    }
    @Override public boolean onSurfaceTextureDestroyed(SurfaceTexture texture) {
        ready = false;
        if (feed != null) {
            ++feedGeneration;
            feed.close();
            feed = null;
        }
        // Surface replacement during rotation must not close a paired socket. No
        // camera frames are produced without a surface; onPause always stops sharing.
        return true;
    }
    @Override public void onSurfaceTextureUpdated(SurfaceTexture texture) {}

    private void startSharing() {
        if (paused || !resumed || !permitted() || server != null || !view.isAvailable() || camera == null) return;
        int token = ++generation;
        change(Mode.STARTING);
        server = new Sender(new Sender.Listener() {
            @Override public void waiting(int port) {
                runOnUiThread(() -> {
                    if (token != generation) return;
                    if (advertisement == null) {
                        advertisement = new WifiAdvertisement(MainActivity.this, port, () -> {
                            if (token == generation && mode == Mode.WAITING) render();
                        });
                        advertisement.setNetwork(wifi);
                    }
                    boolean live = mode == Mode.LIVE;
                    peer = null;
                    change(Mode.WAITING);
                    if (live) restartPreview();
                });
            }

            @Override public void request(Sender.Session session) {
                runOnUiThread(() -> {
                    if (token != generation) return;
                    peer = session;
                    if (session.isTrusted(preferences.getString(TRUSTED_MAC, null))) {
                        approve(false);
                        return;
                    }
                    mayApprove = false;
                    change(Mode.PAIRING);
                    // Do not treat a tap intended for “pause” as consent to a new Mac.
                    primary.postDelayed(() -> {
                        if (mode == Mode.PAIRING && peer == session) {
                            mayApprove = true;
                            primary.setEnabled(true);
                        }
                    }, 650);
                });
            }

            @Override public void commandsReady(Sender.Session session) {
                runOnUiThread(() -> {
                    if (token == generation && peer == session) processCommands();
                });
            }

            @Override public void failed() {
                runOnUiThread(() -> {
                    if (token != generation) return;
                    stopServer();
                    change(Mode.NETWORK_ERROR);
                    restartPreview();
                });
            }
        });
        server.start(Sender.PORT);
    }

    private void stopServer() {
        ++generation;
        if (advertisement != null) advertisement.setNetwork(null);
        advertisement = null;
        if (server != null) server.close();
        server = null;
        peer = null;
    }

    private void stopSharing() {
        boolean wasLive = mode == Mode.LIVE;
        stopServer();
        change(Mode.IDLE);
        if (wasLive || !resumed) restartPreview();
    }

    private void approve(boolean remember) {
        if (!resumed || paused || peer == null || !peer.approve()) return;
        if (remember) preferences.edit().putString(TRUSTED_MAC, peer.verifiedMac()).apply();
        change(Mode.LIVE);
        restartPreview();
    }

    private void forgetMac() {
        preferences.edit().remove(TRUSTED_MAC).apply();
        if (mode == Mode.LIVE) {
            peer.close();
            peer = null;
            change(Mode.WAITING);
            restartPreview();
        } else {
            render();
        }
    }

    private void setPaused(boolean value) {
        paused = value;
        preferences.edit().putBoolean(PAUSED, value).apply();
        if (value) stopSharing();
        else startSharing();
    }

    private void primaryAction() {
        switch (mode) {
            case PERMISSION -> {
                if (shouldShowRequestPermissionRationale(Manifest.permission.CAMERA)) {
                    requestPermissions(new String[]{Manifest.permission.CAMERA}, 1);
                } else {
                    startActivity(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            Uri.parse("package:" + getPackageName())));
                }
            }
            case CAMERA_ERROR -> activate();
            case IDLE -> setPaused(!paused);
            case NETWORK_ERROR -> startSharing();
            case PAIRING -> {
                if (mayApprove) approve(true);
            }
            default -> setPaused(true);
        }
    }

    private void change(Mode next) {
        if (choices != null) choices.dismiss();
        if (mode == Mode.PAIRING || next == Mode.LIVE || next == Mode.IDLE) controls.dismiss();
        mode = next;
        if (server != null || next == Mode.STARTING) {
            getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        } else {
            getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        }
        render();
        if (resumed && (mode == Mode.PAIRING || mode == Mode.PERMISSION
                || mode == Mode.CAMERA_ERROR || mode == Mode.NETWORK_ERROR)) openControls();
    }

    private void render() {
        renderSettings();
        swap.setVisibility(hasBoth && permitted() ? View.VISIBLE : View.GONE);
        mirror.setVisibility(permitted() ? View.VISIBLE : View.GONE);
        mirror.setSelected(mirrored);
        mirror.setColorFilter(mirrored ? INK : WHITE);
        mirror.setBackground(shape(mirrored ? MINT : GLASS, 24));
        mirror.setContentDescription(mirrored ? "좌우 반전 끄기" : "좌우 반전 켜기");
        secondary.setVisibility(mode == Mode.PAIRING ? View.VISIBLE : View.GONE);
        forget.setVisibility(preferences.contains(TRUSTED_MAC) && mode != Mode.PAIRING ? View.VISIBLE : View.GONE);
        number.setVisibility(View.GONE);
        primary.setEnabled(mode != Mode.PAIRING || mayApprove);
        primary.setTextColor(INK);
        primary.setBackground(shape(MINT, 16));
        switch (mode) {
            case IDLE, STARTING -> {
                if (paused) show("일시 정지", MUTED, "카메라 공유가 꺼져 있어요",
                        "다시 시작할 때까지 Mac에서 이 기기를 찾거나 연결할 수 없어요.", "공유 재개");
                else show("연결 대기", MINT, "연결 준비 중", "카메라와 네트워크를 준비하고 있어요.", "공유 일시 정지");
            }
            case WAITING -> {
                String name = advertisement.publishedName();
                if (name != null) {
                    String fallback = ip == null ? "USB로도 연결할 수 있어요." : "목록에 없으면 IP 주소 " + ip + "를 입력하세요.";
                    show("연결 대기", MINT, "Wi-Fi 기기 이름", "Mac 목록에서 이 기기를 선택하세요. " + fallback, "공유 일시 정지");
                    showNumber(name);
                } else if (ip != null) {
                    show("연결 대기", MINT, "Wi-Fi 주소", "Mac 목록에서 기기를 선택하세요. 목록에 없으면 위 주소를 입력하거나 USB로 연결하세요.", "공유 일시 정지");
                    showNumber(ip);
                } else {
                    show("연결 대기", MINT, "USB로 연결", "USB 디버깅을 허용하고 Mac 목록에서 기기를 선택하세요. 같은 Wi-Fi로도 연결할 수 있어요.", "공유 일시 정지");
                }
            }
            case PAIRING -> {
                String remember = preferences.contains(TRUSTED_MAC) ? "기존 Mac 대신 이 Mac을 기억해요." : "이 Mac을 기억해요.";
                show("승인 요청", MINT, "연결 코드 확인", "Mac과 코드가 같을 때만 허용하세요. " + remember
                        + " 삭제하기 전까지 다음 연결은 자동으로 허용됩니다.", "허용 및 기억");
                showNumber(peer.code());
            }
            case LIVE -> {
                String connection = peer.connectionLabel();
                String address = ip == null ? "" : " Wi-Fi 주소: " + ip;
                show(connection, MINT, connection + " · Mac으로 전송 중",
                        "영상을 보내는 동안 이 화면을 열어 두세요." + address, "공유 일시 정지");
                primary.setTextColor(RED);
                primary.setBackground(shape(0xff39232d, 16));
            }
            case PERMISSION -> show("권한 필요", RED, "카메라 접근 필요",
                    "미리보기와 영상 전송을 위해 카메라 권한을 허용하세요.", "카메라 권한 설정");
            case CAMERA_ERROR -> show("카메라 오류", RED, "카메라를 열 수 없어요",
                    "다른 카메라 앱을 닫거나 렌즈를 전환한 뒤 다시 시도하세요.", "다시 시도");
            case NETWORK_ERROR -> show("연결 오류", RED, "연결을 준비할 수 없어요",
                    "네트워크 설정과 포트 49172 사용 여부를 확인하세요.", "다시 시도");
        }
    }

    private void show(String badge, int color, String headline, String note, String action) {
        status.setText(badge);
        statusDot.setBackground(shape(color, 5));
        pill.setContentDescription(badge + ", 연결 설정 열기");
        title.setText(headline);
        detail.setText(note);
        primary.setText(action);
    }

    private void showNumber(String text) {
        number.setText(text);
        number.setVisibility(View.VISIBLE);
    }

    @SuppressWarnings("deprecation")
    private void hideSystemBars() {
        Window window = getWindow();
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false);
            WindowInsetsController controller = window.getInsetsController();
            if (controller != null) {
                controller.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
                controller.hide(WindowInsets.Type.systemBars());
            }
        } else {
            window.getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                    | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    | View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY | View.SYSTEM_UI_FLAG_FULLSCREEN
                    | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION);
        }
    }

    @Override public void onWindowFocusChanged(boolean focus) {
        super.onWindowFocusChanged(focus);
        if (focus) hideSystemBars();
    }

    @SuppressWarnings("deprecation")
    private void createUi() {
        WindowManager.LayoutParams attributes = getWindow().getAttributes();
        attributes.layoutInDisplayCutoutMode = Build.VERSION.SDK_INT >= 30
                ? WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                : WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES;
        getWindow().setAttributes(attributes);
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);
        view = new TextureView(this);
        view.setOpaque(false);
        view.setSurfaceTextureListener(this);
        root.addView(view, MATCH, MATCH);

        // Only controls respect insets: the live image spans the entire physical display.
        LinearLayout toolbar = new LinearLayout(this);
        toolbar.setGravity(Gravity.CENTER_VERTICAL);
        root.setOnApplyWindowInsetsListener((v, insets) -> {
            int left, top, right;
            if (Build.VERSION.SDK_INT >= 30) {
                android.graphics.Insets safe = insets.getInsetsIgnoringVisibility(
                        WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                left = safe.left;
                top = safe.top;
                right = safe.right;
            } else {
                DisplayCutout cutout = insets.getDisplayCutout();
                left = Math.max(insets.getStableInsetLeft(), cutout == null ? 0 : cutout.getSafeInsetLeft());
                top = Math.max(insets.getStableInsetTop(), cutout == null ? 0 : cutout.getSafeInsetTop());
                right = Math.max(insets.getStableInsetRight(), cutout == null ? 0 : cutout.getSafeInsetRight());
            }
            toolbar.setPadding(left + dp(16), top + dp(10), right + dp(16), 0);
            return insets;
        });
        root.addView(toolbar, MATCH, WRAP);
        pill = new LinearLayout(this);
        pill.setGravity(Gravity.CENTER_VERTICAL);
        pill.setPadding(dp(15), 0, dp(15), 0);
        pill.setBackground(shape(GLASS, 24));
        pill.setOnClickListener(v -> openControls());
        statusDot = new View(this);
        pill.addView(statusDot, dp(9), dp(9));
        status = label(14, WHITE, true);
        status.setPadding(dp(9), 0, 0, 0);
        status.setSingleLine(true);
        status.setEllipsize(android.text.TextUtils.TruncateAt.END);
        pill.addView(status);
        FrameLayout leftSlot = new FrameLayout(this);
        leftSlot.addView(pill, new FrameLayout.LayoutParams(WRAP, dp(42), Gravity.CENTER_VERTICAL));
        toolbar.addView(leftSlot, new LinearLayout.LayoutParams(0, dp(48), 1));
        swap = icon(R.drawable.ic_switch);
        swap.setContentDescription("전면·후면 카메라 전환");
        swap.setOnClickListener(v -> {
            selectLens(!front);
            clearZoomBadge();
            if (mode == Mode.CAMERA_ERROR) mode = Mode.IDLE;
            render();
            restartPreview();
        });
        toolbar.addView(swap, dp(48), dp(48));
        mirror = icon(R.drawable.ic_mirror);
        mirror.setOnClickListener(v -> {
            mirrored = !mirrored;
            if (feed != null) feed.updateTransform(mirrored);
            render();
        });
        LinearLayout.LayoutParams right = new LinearLayout.LayoutParams(dp(48), dp(48));
        right.setMarginStart(dp(10));
        toolbar.addView(mirror, right);

        zoomBadge = label(23, WHITE, true);
        zoomBadge.setBackground(shape(GLASS, 26));
        zoomBadge.setPadding(dp(20), dp(11), dp(20), dp(11));
        zoomBadge.setAlpha(0f);
        root.addView(zoomBadge, new FrameLayout.LayoutParams(WRAP, WRAP, Gravity.CENTER));
        pinch = new ScaleGestureDetector(this, new ScaleGestureDetector.SimpleOnScaleGestureListener() {
            @Override public boolean onScale(ScaleGestureDetector gesture) {
                if (feed == null || controls.isShowing()) return false;
                zoom = feed.scaleZoom(gesture.getScaleFactor());
                zoomBadge.removeCallbacks(fadeZoom);
                zoomBadge.animate().cancel();
                zoomBadge.setText(String.format(Locale.ROOT, "%.1f×", zoom));
                zoomBadge.setAlpha(1f);
                zoomBadge.postDelayed(fadeZoom, 900);
                return true;
            }
        });
        pinch.setQuickScaleEnabled(false);
        makeControls();
        setContentView(root);
        hideSystemBars();
        render();
    }

    private ImageButton icon(int drawable) {
        ImageButton button = new ImageButton(this);
        button.setImageResource(drawable);
        button.setBackground(shape(GLASS, 24));
        button.setPadding(0, 0, 0, 0);
        return button;
    }

    @Override public boolean onTouchEvent(MotionEvent event) {
        if (pinch == null) return super.onTouchEvent(event);
        pinch.onTouchEvent(event);
        return true;
    }

    private void clearZoomBadge() {
        zoomBadge.removeCallbacks(fadeZoom);
        zoomBadge.animate().cancel();
        zoomBadge.setAlpha(0f);
    }

    private void makeControls() {
        controls = new Dialog(this);
        controls.requestWindowFeature(Window.FEATURE_NO_TITLE);
        controls.setOnCancelListener(dialog -> {
            if (mode == Mode.PAIRING && peer != null) peer.close();
        });
        controls.setCanceledOnTouchOutside(true);
        ScrollView scroll = new ScrollView(this);
        LinearLayout card = new LinearLayout(this);
        card.setGravity(Gravity.CENTER_VERTICAL);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(22), dp(24), dp(22), dp(20));
        title = label(19, WHITE, true);
        card.addView(title);
        number = label(30, MINT, true);
        number.setTypeface(Typeface.MONOSPACE, Typeface.BOLD);
        number.setSingleLine(true);
        number.setEllipsize(android.text.TextUtils.TruncateAt.END);
        number.setAutoSizeTextTypeUniformWithConfiguration(16, 30, 1, android.util.TypedValue.COMPLEX_UNIT_SP);
        card.addView(number, MATCH, dp(46));
        detail = label(14, MUTED, false);
        detail.setLineSpacing(dp(2), 1);
        detail.setPadding(0, dp(7), 0, dp(16));
        card.addView(detail);
        videoSettings = new LinearLayout(this);
        videoSettings.setOrientation(LinearLayout.VERTICAL);
        videoSettings.setPadding(0, 0, 0, dp(18));
        settingsTitle = label(14, WHITE, true);
        settingsTitle.setPadding(0, 0, 0, dp(9));
        videoSettings.addView(settingsTitle);
        LinearLayout options = new LinearLayout(this);
        resolution = settingsButton(true);
        frameRate = settingsButton(false);
        LinearLayout.LayoutParams sizeButton = new LinearLayout.LayoutParams(0, dp(48), 1.55f);
        sizeButton.setMarginEnd(dp(9));
        options.addView(resolution, sizeButton);
        options.addView(frameRate, new LinearLayout.LayoutParams(0, dp(48), 1));
        videoSettings.addView(options, MATCH, WRAP);
        card.addView(videoSettings, MATCH, WRAP);
        LinearLayout actions = new LinearLayout(this);
        secondary = label(16, WHITE, true);
        secondary.setText("거절");
        secondary.setGravity(Gravity.CENTER);
        secondary.setBackground(shape(PANEL, 16));
        secondary.setOnClickListener(v -> { if (peer != null) peer.close(); });
        LinearLayout.LayoutParams secondarySize = new LinearLayout.LayoutParams(0, dp(54), 1);
        secondarySize.setMarginEnd(dp(12));
        actions.addView(secondary, secondarySize);
        primary = label(16, INK, true);
        primary.setGravity(Gravity.CENTER);
        primary.setOnClickListener(v -> {
            if (mode != Mode.PAIRING) controls.dismiss();
            primaryAction();
        });
        actions.addView(primary, new LinearLayout.LayoutParams(0, dp(54), 1));
        card.addView(actions, MATCH, WRAP);
        forget = label(14, MUTED, false);
        forget.setText(R.string.forget_mac);
        forget.setGravity(Gravity.CENTER);
        forget.setOnClickListener(v -> forgetMac());
        card.addView(forget, MATCH, dp(46));
        scroll.addView(card, MATCH, WRAP);
        controls.setContentView(scroll);
        controls.getWindow().setBackgroundDrawable(shape(INK, 24));
        controls.getWindow().setDimAmount(0.45f);
    }

    private TextView settingsButton(boolean showSizes) {
        TextView button = label(14, MINT, true);
        button.setGravity(Gravity.CENTER);
        button.setBackground(shape(PANEL, 12));
        button.setSingleLine(true);
        button.setAutoSizeTextTypeUniformWithConfiguration(10, 14, 1, android.util.TypedValue.COMPLEX_UNIT_SP);
        button.setOnClickListener(v -> openChoices(v, showSizes));
        return button;
    }

    private void renderSettings() {
        swap.setEnabled(ready || mode == Mode.CAMERA_ERROR);
        boolean visible = camera != null && mode != Mode.PAIRING && mode != Mode.PERMISSION && mode != Mode.CAMERA_ERROR;
        videoSettings.setVisibility(visible ? View.VISIBLE : View.GONE);
        if (!visible) return;
        String lens = front ? "전면 카메라" : "후면 카메라";
        String description = ready ? "영상 설정 · " + lens : "영상 설정 적용 중…";
        settingsTitle.setText(description);
        String size = profile.resolution() + "  ▾";
        String fps = profile.fps() + " FPS  ▾";
        resolution.setText(size);
        resolution.setContentDescription("해상도 선택, " + profile.resolution());
        frameRate.setText(fps);
        frameRate.setContentDescription("프레임 속도 선택, " + profile.fps() + " FPS");
        resolution.setEnabled(ready);
        frameRate.setEnabled(ready);
        videoSettings.setAlpha(ready ? 1f : 0.65f);
    }

    private void openChoices(View anchor, boolean showSizes) {
        if (!ready) return;
        int token = feedGeneration;
        choices = new PopupMenu(this, anchor);
        List<VideoProfile> available = camera.profiles();
        String previous = null;
        for (VideoProfile option : available) {
            if (showSizes) {
                if (option.resolution().equals(previous)) continue;
                previous = option.resolution();
            } else if (!option.resolution().equals(profile.resolution())) continue;
            String text = showSizes ? option.resolution() : option.fps() + " FPS";
            boolean selected = showSizes ? option.resolution().equals(profile.resolution()) : option.equals(profile);
            choices.getMenu().add(text).setCheckable(true).setChecked(selected).setOnMenuItemClickListener(item -> {
                if (token != feedGeneration || !ready) return true;
                VideoProfile next = showSizes ? profile.closest(available, option.resolution()) : option;
                if (!next.equals(profile)) {
                    profile = next;
                    restartPreview();
                }
                return true;
            });
        }
        choices.setOnDismissListener(menu -> { if (choices == menu) choices = null; });
        choices.show();
    }

    private void openControls() {
        if (isFinishing() || isDestroyed()) return;
        clearZoomBadge();
        if (!controls.isShowing()) controls.show();
        int width = getResources().getConfiguration().screenWidthDp;
        controls.getWindow().setLayout(dp(Math.min(406, Math.max(208, width - 40))), WRAP);
    }

    @Override public void onConfigurationChanged(Configuration configuration) {
        super.onConfigurationChanged(configuration);
        if (controls.isShowing()) openControls();
        refreshOrientation();
    }

    private void refreshOrientation() {
        // Re-evaluate the notch side even when a 180° turn leaves the layout size unchanged.
        getWindow().getDecorView().requestApplyInsets();
        if (feed != null) feed.updateTransform();
        // A 90° turn also triggers onSurfaceTextureSizeChanged with the new view dimensions.
    }

    private TextView label(int sp, int color, boolean bold) {
        TextView text = new TextView(this);
        text.setTextSize(sp);
        text.setTextColor(color);
        text.setIncludeFontPadding(false);
        if (bold) text.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        return text;
    }

    private GradientDrawable shape(int color, int radius) {
        GradientDrawable drawable = new GradientDrawable();
        drawable.setColor(color);
        drawable.setCornerRadius(dp(radius));
        return drawable;
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }
}
