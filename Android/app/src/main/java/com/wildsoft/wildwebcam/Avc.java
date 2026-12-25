package com.wildsoft.wildwebcam;

import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/** Normalizes Android's Annex B or length-prefixed encoder output to one RC03 access unit. */
final class Avc {
    private byte[] sps;
    private byte[] pps;

    record Frame(byte[] bytes, boolean key) {}

    Frame consume(byte[] encoded, int quarterTurns, boolean mirrored) {
        List<byte[]> units = split(encoded);
        boolean idr = false;
        boolean picture = false;
        int size = 1;
        List<byte[]> body = new ArrayList<>();
        for (byte[] unit : units) {
            int type = unit[0] & 31;
            if (type == 7) sps = unit;
            else if (type == 8) pps = unit;
            else {
                idr |= type == 5;
                picture |= type == 5 || type == 1;
                body.add(unit);
                size += 4 + unit.length;
            }
        }
        if (!picture) return null;
        if (idr) {
            if (sps == null || pps == null) return null;
            size += sps.length + pps.length + 8;
        }
        int orientation = (quarterTurns & 3) | (mirrored ? 0x04 : 0);
        ByteBuffer packet = ByteBuffer.allocate(size).put((byte) orientation);
        if (idr) packet.putInt(sps.length).put(sps).putInt(pps.length).put(pps);
        for (byte[] unit : body) packet.putInt(unit.length).put(unit);
        return new Frame(packet.array(), idr);
    }

    private static List<byte[]> split(byte[] encoded) {
        List<byte[]> units = new ArrayList<>();
        ByteBuffer lengths = ByteBuffer.wrap(encoded);
        while (lengths.remaining() >= 5) {
            int n = lengths.getInt();
            if (n <= 0 || n > lengths.remaining()) break;
            byte[] nal = new byte[n];
            lengths.get(nal);
            units.add(nal);
            if (!lengths.hasRemaining()) return units;
        }
        units.clear();
        int start = -1;
        for (int i = 2; i < encoded.length; i++) {
            if (encoded[i] == 1 && encoded[i - 1] == 0 && encoded[i - 2] == 0) {
                int end = i - 2;
                if (end > 0 && encoded[end - 1] == 0) end--;
                if (start >= 0 && end > start) units.add(Arrays.copyOfRange(encoded, start, end));
                start = i + 1;
            }
        }
        if (start < 0) start = 0; // Some codecs return a bare parameter set in csd-0/1.
        if (start < encoded.length) units.add(Arrays.copyOfRange(encoded, start, encoded.length));
        return units;
    }
}
