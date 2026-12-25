package com.wildsoft.wildwebcam;

import java.io.DataInputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;

/** Pipe-only fixture. No camera or network access. */
public final class Interop {
    public static void main(String[] args) throws Exception {
        Pairing sender = new Pairing();
        DataInputStream input = new DataInputStream(System.in);
        byte[] hello = new byte[Pairing.HELLO_SIZE];
        input.readFully(hello);
        Pairing.validateHello(hello);
        System.out.write(sender.hello());
        System.out.flush();

        byte[] identity = new byte[65];
        input.readFully(identity);
        byte[] signature = new byte[input.readUnsignedByte()];
        input.readFully(signature);
        Pairing.Channel channel = sender.establish(hello, identity, signature);
        System.out.write(channel.code.getBytes(StandardCharsets.US_ASCII));
        VideoProfile selected = new VideoProfile(1280, 720, 30);
        List<VideoProfile> profiles = List.of(selected, new VideoProfile(3840, 2160, 60));
        System.out.write(channel.seal(VideoProfile.snapshot(false, profiles, selected, false)));
        System.out.flush();
        for (int i = 0; i < 3; i++) {
            if (input.readInt() != 23) throw new IllegalArgumentException("bad command size");
            byte[] record = new byte[23];
            input.readFully(record);
            VideoProfile request = VideoProfile.requested(channel.openCommand(record), false, profiles);
            if (request != null) selected = request;
            System.out.write(channel.seal(VideoProfile.snapshot(false, profiles, selected, request == null)));
            System.out.write(channel.seal(new byte[]{(byte) i, 0, 0, 0, 2, 65, 1}));
        }
        System.out.flush();
    }
}
