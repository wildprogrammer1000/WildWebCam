package com.wildsoft.wildwebcam;

import android.content.Context;
import android.net.Network;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;

import java.nio.charset.StandardCharsets;
import java.util.Objects;

/** Optional DNS-SD publication for the lifetime of one listening socket. State lives on main. */
final class WifiAdvertisement {
    private final Handler main = new Handler(Looper.getMainLooper());
    private final NsdManager manager;
    private final int port;
    private final Runnable onChange;
    private String name;
    private Network network;
    private Registration registration;
    private boolean visible;

    WifiAdvertisement(Context context, int port, Runnable onChange) {
        manager = context.getSystemService(NsdManager.class);
        this.port = port;
        this.onChange = onChange;
        String device = null;
        try {
            device = Settings.Global.getString(context.getContentResolver(), Settings.Global.DEVICE_NAME);
        } catch (SecurityException ignored) {
            // Some manufacturers restrict access to the custom device name.
        }
        name = instanceName(device, Build.MODEL);
    }

    static String instanceName(String device, String model) {
        for (String candidate : new String[]{device, model}) {
            if (candidate == null) continue;
            String value = candidate.replaceAll("\\p{Cntrl}", " ").trim();
            if (value.isEmpty()) continue;
            // DNS labels are limited to 63 UTF-8 bytes. Leave room for an NSD conflict suffix.
            while (value.getBytes(StandardCharsets.UTF_8).length > 55) {
                value = value.substring(0, value.offsetByCodePoints(value.length(), -1));
            }
            return value.trim();
        }
        return "Android";
    }

    String publishedName() {
        return visible ? name : null;
    }

    // Called only after bind succeeds. Null stops advertising, including on pause and Wi-Fi loss.
    void setNetwork(Network next) {
        if (Objects.equals(network, next)) return;
        network = next;
        visible = false;
        if (registration != null) {
            registration.unregister();
            registration = null;
        }
        if (network == null || manager == null) return;
        NsdServiceInfo info = new NsdServiceInfo();
        info.setServiceName(name);
        info.setServiceType("_wildwebcam._tcp.");
        info.setPort(port);
        if (Build.VERSION.SDK_INT >= 33) info.setNetwork(network);
        registration = new Registration();
        try {
            manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, registration);
        } catch (RuntimeException unavailable) {
            // The TCP listener remains usable through IP and USB even without an mDNS daemon.
            registration = null;
        }
    }

    private final class Registration implements NsdManager.RegistrationListener {
        @Override public void onServiceRegistered(NsdServiceInfo info) {
            main.post(() -> {
                if (registration != this) return;
                name = info.getServiceName(); // NSD resolves collisions and may assign a suffix.
                visible = true;
                onChange.run();
            });
        }

        @Override public void onRegistrationFailed(NsdServiceInfo info, int code) {
            main.post(() -> {
                if (registration != this) return;
                visible = false;
                registration = null;
                onChange.run();
            });
        }

        void unregister() {
            try {
                manager.unregisterService(this);
            } catch (RuntimeException ignored) {
                // Registration may already have failed or been removed on network loss.
            }
        }

        @Override public void onServiceUnregistered(NsdServiceInfo info) {}
        @Override public void onUnregistrationFailed(NsdServiceInfo info, int code) {}
    }
}
