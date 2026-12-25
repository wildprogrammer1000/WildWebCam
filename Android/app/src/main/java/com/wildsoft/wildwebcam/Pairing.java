package com.wildsoft.wildwebcam;

import java.math.BigInteger;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.KeyFactory;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.PublicKey;
import java.security.Signature;
import java.security.interfaces.ECPublicKey;
import java.security.spec.ECGenParameterSpec;
import java.security.spec.ECPoint;
import java.security.spec.ECPublicKeySpec;
import java.util.Arrays;
import java.util.Locale;

import javax.crypto.Cipher;
import javax.crypto.KeyAgreement;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/** A fresh instance per connection. Wire format is defined in the root PROTOCOL.md. */
final class Pairing {
    static final int HELLO_SIZE = 69;
    private static final int MAGIC = 0x52433033; // RC03
    private final KeyPair keys;
    private final ECPublicKey publicKey;

    Pairing() throws GeneralSecurityException {
        KeyPairGenerator generator = KeyPairGenerator.getInstance("EC");
        generator.initialize(new ECGenParameterSpec("secp256r1"));
        keys = generator.generateKeyPair();
        publicKey = (ECPublicKey) keys.getPublic();
    }

    private static byte[] coordinate(BigInteger value) {
        byte[] bytes = value.toByteArray();
        byte[] result = new byte[32];
        int count = Math.min(bytes.length, result.length);
        System.arraycopy(bytes, bytes.length - count, result, result.length - count, count);
        return result;
    }

    byte[] hello() {
        ECPoint point = publicKey.getW();
        return ByteBuffer.allocate(HELLO_SIZE).putInt(MAGIC).put((byte) 4)
                .put(coordinate(point.getAffineX())).put(coordinate(point.getAffineY())).array();
    }

    static void validateHello(byte[] client) throws GeneralSecurityException {
        if (client.length != HELLO_SIZE || ByteBuffer.wrap(client).getInt() != MAGIC || client[4] != 4) {
            throw new GeneralSecurityException("Invalid WildWebCam hello");
        }
    }

    Channel establish(byte[] client, byte[] identity, byte[] der) throws GeneralSecurityException {
        validateHello(client);
        verifyClient(client, identity, der);
        KeyAgreement ecdh = KeyAgreement.getInstance("ECDH");
        ecdh.init(keys.getPrivate());
        ecdh.doPhase(decodeKey(Arrays.copyOfRange(client, 4, HELLO_SIZE)), true);
        byte[] salt = ByteBuffer.allocate(2 * HELLO_SIZE).put(client).put(hello()).array();
        return new Channel(derive(ecdh.generateSecret(), salt, identity));
    }

    private PublicKey decodeKey(byte[] x963) throws GeneralSecurityException {
        if (x963.length != 65 || x963[0] != 4) throw new GeneralSecurityException("Invalid P-256 key");
        ECPoint point = new ECPoint(new BigInteger(1, Arrays.copyOfRange(x963, 1, 33)),
                new BigInteger(1, Arrays.copyOfRange(x963, 33, 65)));
        ECPublicKeySpec spec = new ECPublicKeySpec(point, publicKey.getParams());
        return KeyFactory.getInstance("EC").generatePublic(spec);
    }

    // Bind the persistent identity to BOTH fresh ephemeral keys before considering trust.
    private void verifyClient(byte[] client, byte[] identity, byte[] der) throws GeneralSecurityException {
        if (der.length < 8 || der.length > 72) throw new GeneralSecurityException("Invalid proof size");
        Signature verifier = Signature.getInstance("SHA256withECDSA");
        verifier.initVerify(decodeKey(identity));
        verifier.update("WildWebCam/client/v2".getBytes(StandardCharsets.US_ASCII));
        verifier.update(client);
        verifier.update(hello());
        verifier.update(identity);
        if (!verifier.verify(der)) throw new GeneralSecurityException("Invalid Mac proof");
    }

    // RFC 5869 extract, then two expand blocks for 32 bytes of key and 4 bytes of code.
    static byte[] derive(byte[] secret, byte[] salt, byte[] identity) throws GeneralSecurityException {
        byte[] label = "WildWebCam/v2".getBytes(StandardCharsets.US_ASCII);
        byte[] info = ByteBuffer.allocate(label.length + identity.length).put(label).put(identity).array();
        Mac hmac = Mac.getInstance("HmacSHA256");
        hmac.init(new SecretKeySpec(salt, "HmacSHA256"));
        byte[] prk = hmac.doFinal(secret);
        hmac.init(new SecretKeySpec(prk, "HmacSHA256"));
        hmac.update(info);
        byte[] first = hmac.doFinal(new byte[]{1});
        hmac.update(first);
        hmac.update(info);
        byte[] second = hmac.doFinal(new byte[]{2});
        return ByteBuffer.allocate(36).put(first).put(second, 0, 4).array();
    }

    static final class Channel {
        final String code;
        private final SecretKeySpec key;
        private long counter, commandCounter;

        Channel(byte[] material) {
            key = new SecretKeySpec(material, 0, 32, "AES");
            long number = Integer.toUnsignedLong(ByteBuffer.wrap(material, 32, 4).getInt());
            code = String.format(Locale.ROOT, "%06d", number % 1_000_000L);
        }

        byte[] openCommand(byte[] record) throws GeneralSecurityException {
            if (record.length != 23 || commandCounter < 0) throw new GeneralSecurityException("Invalid command");
            Cipher aes = Cipher.getInstance("AES/GCM/NoPadding");
            byte[] nonce = ByteBuffer.allocate(12).putInt(1).putLong(commandCounter++).array();
            aes.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(128, nonce));
            return aes.doFinal(record);
        }

        byte[] seal(byte[] frame) throws GeneralSecurityException {
            if (frame.length + 16 > 4_194_304 || counter < 0) {
                throw new GeneralSecurityException("Invalid packet");
            }
            Cipher aes = Cipher.getInstance("AES/GCM/NoPadding");
            byte[] nonce = ByteBuffer.allocate(12).putInt(0).putLong(counter++).array();
            aes.init(Cipher.ENCRYPT_MODE, key, new GCMParameterSpec(128, nonce));
            byte[] packet = ByteBuffer.allocate(frame.length + 20).putInt(frame.length + 16).array();
            aes.doFinal(frame, 0, frame.length, packet, 4);
            return packet;
        }
    }
}
