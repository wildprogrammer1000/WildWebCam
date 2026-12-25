package com.wildsoft.wildwebcam;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertTrue;

import org.junit.Test;
import java.nio.charset.StandardCharsets;

public final class WifiAdvertisementTest {
    @Test public void usesSystemDeviceNameWithFallbacks() {
        assertEquals("승주의 Galaxy", WifiAdvertisement.instanceName("  승주의 Galaxy  ", "SM-123"));
        assertEquals("Pixel 9", WifiAdvertisement.instanceName(null, "Pixel 9"));
        assertEquals("Android", WifiAdvertisement.instanceName(" \n ", null));
    }

    @Test public void leavesRoomForConflictSuffixWithoutSplittingEmoji() {
        String prefix = "가".repeat(17) + "📷";
        String name = WifiAdvertisement.instanceName(prefix + "📱 테스트", "fallback");
        assertEquals(prefix, name);
        assertTrue(name.getBytes(StandardCharsets.UTF_8).length <= 55);
    }
}
