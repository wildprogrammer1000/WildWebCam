package com.wildsoft.wildwebcam;

import static org.junit.Assert.*;

import org.junit.Test;

import java.io.DataInputStream;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.KeyPair;
import java.security.KeyFactory;
import java.security.spec.X509EncodedKeySpec;
import java.security.KeyPairGenerator;
import java.security.Signature;
import java.security.spec.ECGenParameterSpec;
import java.util.Arrays;
import java.util.Base64;
import java.util.HexFormat;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import javax.crypto.Cipher;
import javax.crypto.KeyAgreement;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

public final class ProtocolTest {
    private static class MacIdentity {
        final KeyPair pair;
        final byte[] identity;

        MacIdentity() throws GeneralSecurityException {
            KeyPairGenerator generator = KeyPairGenerator.getInstance("EC");
            generator.initialize(new ECGenParameterSpec("secp256r1"));
            pair = generator.generateKeyPair();
            byte[] encoded = pair.getPublic().getEncoded();
            identity = Arrays.copyOfRange(encoded, encoded.length - 65, encoded.length);
        }

        byte[] signature(byte[] client, byte[] server) throws GeneralSecurityException {
            Signature signer = Signature.getInstance("SHA256withECDSA");
            signer.initSign(pair.getPrivate());
            signer.update("WildWebCam/client/v2".getBytes(StandardCharsets.US_ASCII));
            signer.update(client);
            signer.update(server);
            signer.update(identity);
            return signer.sign();
        }

        byte[] proof(byte[] client, byte[] server) throws GeneralSecurityException {
            byte[] signature = signature(client, server);
            return ByteBuffer.allocate(66 + signature.length).put(identity).put((byte) signature.length)
                    .put(signature).array();
        }

        byte[] command(byte[] client, byte[] server, byte[] identity) throws Exception {
            byte[] encoded = pair.getPublic().getEncoded();
            System.arraycopy(server, 4, encoded, encoded.length - 65, 65);
            KeyAgreement secret = KeyAgreement.getInstance("ECDH");
            secret.init(pair.getPrivate());
            secret.doPhase(KeyFactory.getInstance("EC").generatePublic(new X509EncodedKeySpec(encoded)), true);
            byte[] salt = ByteBuffer.allocate(138).put(client).put(server).array();
            byte[] material = Pairing.derive(secret.generateSecret(), salt, identity);
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            byte[] nonce = ByteBuffer.allocate(12).putInt(1).putLong(0).array();
            cipher.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(material, 0, 32, "AES"), new GCMParameterSpec(128, nonce));
            byte[] plain = HexFormat.of().parseHex("8100050002d01e");
            return ByteBuffer.allocate(27).putInt(23).put(cipher.doFinal(plain)).array();
        }

        String key() {
            return Base64.getEncoder().encodeToString(identity);
        }
    }

    @Test public void independentHkdfVector() throws Exception {
        byte[] secret = new byte[32], transcript = new byte[138];
        for (int i = 0; i < transcript.length; i++) transcript[i] = (byte) i;
        System.arraycopy(transcript, 0, secret, 0, secret.length);
        byte[] identity = new byte[65];
        identity[0] = 4;
        System.arraycopy(transcript, 0, identity, 1, 64);
        byte[] result = Pairing.derive(secret, transcript, identity);
        assertEquals("542f04b9a9ff32809c7f7f97f76f1461ca4c0d81b3ebea9bfdcb41f6c329d6c4b5d92a69",
                HexFormat.of().formatHex(result));
        assertEquals("908265", new Pairing.Channel(result).code);
    }

    @Test public void rejectsInvalidHelloAndOversizedPackets() throws Exception {
        Pairing pairing = new Pairing();
        byte[] legacy = pairing.hello();
        for (byte version : new byte[]{'1', '2'}) {
            legacy[3] = version;
            assertThrows(GeneralSecurityException.class, () -> Pairing.validateHello(legacy));
        }
        byte[] notPoint = new byte[69];
        System.arraycopy(pairing.hello(), 0, notPoint, 0, 5);
        MacIdentity mac = new MacIdentity();
        assertThrows(GeneralSecurityException.class, () -> pairing.establish(notPoint, mac.identity,
                mac.signature(notPoint, pairing.hello())));
        byte[] client = new Pairing().hello();
        Pairing.Channel sender = pairing.establish(client, mac.identity, mac.signature(client, pairing.hello()));
        assertThrows(GeneralSecurityException.class, () -> sender.seal(new byte[4_194_304]));
    }

    @Test public void proofMustMatchIdentityAndBothHellos() throws Exception {
        MacIdentity mac = new MacIdentity();
        Pairing server = new Pairing();
        byte[] client = new Pairing().hello();
        byte[] signature = mac.signature(client, server.hello());
        assertThrows(GeneralSecurityException.class,
                () -> server.establish(client, new MacIdentity().identity, signature));
        assertThrows(GeneralSecurityException.class,
                () -> server.establish(new Pairing().hello(), mac.identity, signature));
        assertThrows(GeneralSecurityException.class,
                () -> new Pairing().establish(client, mac.identity, signature));
        assertThrows(GeneralSecurityException.class,
                () -> server.establish(client, mac.identity, new byte[73]));
    }

    @Test public void annexBAndAvccKeepParameterSetsAndRotation() {
        Avc codec = new Avc();
        assertNull(codec.consume(new byte[]{0, 0, 0, 1, 103, 20, 0, 0, 1, 104, 15}, 1, false));
        Avc.Frame key = codec.consume(new byte[]{0, 0, 1, 101, 12}, 1, false);
        assertTrue(key.key());
        assertArrayEquals(new byte[]{1, 0, 0, 0, 2, 103, 20, 0, 0, 0, 2, 104, 15, 0, 0, 0, 2, 101, 12},
                key.bytes());
        Avc.Frame next = codec.consume(new byte[]{0, 0, 0, 2, 65, 1}, -1, false);
        assertFalse(next.key());
        assertArrayEquals(new byte[]{3, 0, 0, 0, 2, 65, 1}, next.bytes());
        assertArrayEquals(key.bytes(), codec.consume(new byte[]{0, 0, 0, 2, 101, 12}, 1, false).bytes());
    }

    @Test public void socketRejectsInvalidProofAndRequiresVerifiedKeyBeforeConsent() throws Exception {
        LinkedBlockingQueue<Integer> ports = new LinkedBlockingQueue<>();
        LinkedBlockingQueue<Sender.Session> requests = new LinkedBlockingQueue<>();
        LinkedBlockingQueue<byte[]> commands = new LinkedBlockingQueue<>();
        try (Sender server = new Sender(new Sender.Listener() {
            public void waiting(int port) { ports.add(port); }
            public void request(Sender.Session session) { requests.add(session); }
            public void commandsReady(Sender.Session session) { commands.add(session.nextCommand()); }
            public void failed() { ports.add(-1); }
        })) {
            server.start(0);
            MacIdentity mac = new MacIdentity();
            String remembered = null;
            for (int pass = 0; pass < 5; pass++) {
                Integer port = ports.poll(3, TimeUnit.SECONDS);
                assertNotNull(port);
                try (Socket client = new Socket("127.0.0.1", port)) {
                    client.setSoTimeout(2000);
                    MacIdentity ephemeral = new MacIdentity();
                    byte[] clientHello = ByteBuffer.allocate(69).putInt(0x52433033).put(ephemeral.identity).array();
                    client.getOutputStream().write(clientHello);
                    DataInputStream in = new DataInputStream(client.getInputStream());
                    byte[] hello = new byte[69];
                    in.readFully(hello);
                    assertEquals(0x52433033, ByteBuffer.wrap(hello).getInt());
                    MacIdentity signer = pass == 4 ? new MacIdentity() : mac;
                    byte[] proof = signer.proof(clientHello, hello);
                    if (pass == 3) proof[proof.length - 1] ^= 1;
                    client.getOutputStream().write(proof);
                    if (pass == 3) {
                        assertEquals(-1, in.read());
                        assertTrue(requests.isEmpty()); // A known key without a valid proof is not a prompt.
                        continue;
                    }
                    Sender.Session session = requests.poll(2, TimeUnit.SECONDS);
                    assertNotNull(session);
                    assertEquals("USB", session.connectionLabel()); // Loopback is a UI label, not a credential.
                    assertTrue(session.code().matches("[0-9]{6}"));
                    assertEquals(signer.key(), session.verifiedMac());
                    assertEquals(pass == 2, session.isTrusted(remembered));
                    assertFalse(session.isTrusted(null));
                    Avc.Frame sample = new Avc.Frame(new byte[]{0, 1, 2}, true);
                    int stream = session.resetStream();
                    VideoProfile profile = new VideoProfile(1280, 720, 30);
                    byte[] settings = VideoProfile.snapshot(false, java.util.List.of(profile), profile, false);
                    session.beginStream(stream, settings);
                    session.offer(stream, sample);
                    client.setSoTimeout(100);
                    assertThrows(SocketTimeoutException.class, in::read);
                    if (pass == 0) {
                        session.close(); // reject
                        assertEquals(-1, in.read());
                    } else if (pass == 1) {
                        assertTrue(session.approve());
                        remembered = session.verifiedMac();
                        session.offer(stream, sample);
                        assertThrows(SocketTimeoutException.class, in::read);
                        client.setSoTimeout(2000);
                        session.beginStream(stream, settings);
                        assertEquals(26, in.readInt());
                        in.readFully(new byte[26]);
                        session.offer(stream, new Avc.Frame(new byte[]{0, 2}, false));
                        client.setSoTimeout(100);
                        assertThrows(SocketTimeoutException.class, in::read);
                        client.setSoTimeout(2000);
                        synchronized (session) {
                            session.offer(stream, new Avc.Frame(new byte[]{0, 1}, true));
                            session.snapshot(settings);
                            int next = session.resetStream();
                            session.beginStream(next, settings);
                            session.offer(next, sample);
                            session.offer(stream, new Avc.Frame(new byte[]{0, 1}, true));
                        }
                        // Only stale video was discarded; both unsealed settings must survive.
                        for (int i = 0; i < 2; i++) {
                            assertEquals(26, in.readInt());
                            in.readFully(new byte[26]);
                        }
                        assertEquals(19, in.readInt());
                        in.readFully(new byte[19]);
                        byte[] command = ephemeral.command(clientHello, hello, signer.identity);
                        client.getOutputStream().write(command, 0, 2);
                        client.getOutputStream().write(command, 2, command.length - 2);
                        assertArrayEquals(HexFormat.of().parseHex("8100050002d01e"), commands.poll(2, TimeUnit.SECONDS));
                        client.getOutputStream().write(command); // Never accept a replay.
                        assertEquals(-1, in.read());
                        assertTrue(commands.isEmpty());
                    }
                    // pass 2 recognizes a fresh proof from the remembered Mac. A different
                    // signer on the same loopback address (pass 4) still needs consent.
                }
            }
            assertNotNull(ports.poll(2, TimeUnit.SECONDS));
        }
    }
}
