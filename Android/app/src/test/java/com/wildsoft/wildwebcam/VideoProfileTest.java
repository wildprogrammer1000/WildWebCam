package com.wildsoft.wildwebcam;

import org.junit.Test;
import static org.junit.Assert.*;

import java.security.GeneralSecurityException;
import java.util.Arrays;
import java.util.HexFormat;
import java.util.List;
import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

public final class VideoProfileTest {
    private final VideoProfile hd = new VideoProfile(1280, 720, 30);
    private final VideoProfile full = new VideoProfile(1920, 1080, 25);
    private final VideoProfile uhd = new VideoProfile(3840, 2160, 60);
    private final List<VideoProfile> modes = List.of(hd, full, uhd);

    @Test public void choosesSavedOr720pAndClosestAvailableFps() {
        assertEquals(hd, VideoProfile.preferred(modes, null));
        assertEquals(hd, VideoProfile.preferred(modes, "unavailable"));
        assertEquals(uhd, VideoProfile.preferred(modes, uhd.key()));
        assertEquals(full, hd.closest(modes, full.resolution()));
        assertEquals(full, hd.closest(List.of(new VideoProfile(1920, 1080, 35), full), full.resolution()));
        assertEquals(4_000_000, hd.bitrate());
        assertTrue(uhd.bitrate() > full.bitrate());
        assertTrue(full.bitrate() > hd.bitrate());
    }

    @Test public void respectsSensorDurationLimitsAndWireBounds() {
        assertTrue(VideoProfile.supportsDuration(60, 16_683_333));
        assertTrue(VideoProfile.supportsDuration(30, 33_333_334));
        assertFalse(VideoProfile.supportsDuration(60, 33_333_333));
        assertFalse(VideoProfile.supportsDuration(30, 41_666_667));
        assertThrows(IllegalArgumentException.class, () -> new VideoProfile(1280, 720, 90));
        assertThrows(IllegalArgumentException.class, () -> new VideoProfile(4096, 2160, 30));
        assertThrows(IllegalArgumentException.class, () -> VideoProfile.snapshot(false, List.of(), hd, false));
    }

    @Test public void snapshotAndCommandValidateLensAndMembership() {
        byte[] snapshot = VideoProfile.snapshot(true, modes, uhd, true);
        assertEquals("8001010302050002d01e07800438190f0008703c", HexFormat.of().formatHex(snapshot));
        byte[] request = HexFormat.of().parseHex("81010f0008703c");
        assertEquals(uhd, VideoProfile.requested(request, true, modes));
        assertNull(VideoProfile.requested(request, false, modes));
        request[6] = 24;
        assertNull(VideoProfile.requested(request, true, modes));
        assertNull(VideoProfile.requested(Arrays.copyOf(request, 3), true, modes));
    }

    @Test public void independentCommandCounterRejectsReplay() throws Exception {
        byte[] material = new byte[36];
        byte[] command = HexFormat.of().parseHex("81010f0008703c");
        Pairing.Channel channel = new Pairing.Channel(material);
        channel.seal(VideoProfile.snapshot(false, modes, hd, false));
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        byte[] nonce = HexFormat.of().parseHex("000000010000000000000000");
        cipher.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(material, 0, 32, "AES"), new GCMParameterSpec(128, nonce));
        byte[] sealed = cipher.doFinal(command);
        assertArrayEquals(command, channel.openCommand(sealed));
        assertThrows(GeneralSecurityException.class, () -> channel.openCommand(sealed));
    }
}
