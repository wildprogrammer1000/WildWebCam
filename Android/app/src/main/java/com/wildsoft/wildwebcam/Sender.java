package com.wildsoft.wildwebcam;

import java.io.Closeable;
import java.io.DataInputStream;
import java.io.IOException;
import java.io.EOFException;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.security.GeneralSecurityException;
import java.util.Base64;
import java.util.ArrayDeque;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.TimeUnit;

/** One socket owner. All listener notifications are serial and delivered off the UI thread. */
final class Sender implements Closeable {
    static final int PORT = 49172;
    private final Listener listener;
    private volatile ServerSocket server;
    private volatile Session current;
    private volatile boolean stopped;

    interface Listener {
        void waiting(int port);
        void request(Session session);
        void commandsReady(Session session);
        void failed();
    }

    Sender(Listener listener) {
        this.listener = listener;
    }

    void start(int port) {
        new Thread(() -> listen(port), "WildWebCam-accept").start();
    }

    private void listen(int port) {
        try (ServerSocket socket = new ServerSocket()) {
            server = socket;
            if (stopped) return;
            socket.setReuseAddress(true);
            socket.bind(new InetSocketAddress(port), 1);
            while (!stopped) {
                listener.waiting(socket.getLocalPort());
                try (Session session = new Session(socket.accept())) {
                    current = session;
                    if (stopped) return;
                    try {
                        session.serve(listener);
                    } catch (IOException | GeneralSecurityException ignored) {
                        // A bad hello, peer disconnect, or timeout must not take down the listener.
                    } finally {
                        current = null;
                    }
                }
            }
        } catch (IOException e) {
            if (!stopped) listener.failed();
        }
    }

    @Override public void close() {
        stopped = true;
        ServerSocket socket = server;
        if (socket != null) {
            try { socket.close(); } catch (IOException ignored) {}
        }
        Session session = current;
        if (session != null) session.close();
    }

    static final class Session implements Closeable {
        private final Socket socket;
        private final ArrayBlockingQueue<byte[]> commands = new ArrayBlockingQueue<>(8);
        private final ArrayDeque<byte[]> pending = new ArrayDeque<>();
        private int generation, queuedFrames;
        private boolean formatReady;
        private Pairing.Channel channel;
        private String verifiedMac;
        private boolean needsKey = true;
        private volatile long lastSent;
        private volatile boolean approved;
        private volatile Thread writer;

        Session(Socket socket) {
            this.socket = socket;
        }

        String code() {
            return channel.code;
        }

        // Display hint only. Authentication never depends on the network address.
        String connectionLabel() {
            return socket.getInetAddress().isLoopbackAddress() ? "USB" : "WIFI";
        }

        String verifiedMac() {
            return verifiedMac;
        }

        boolean isTrusted(String rememberedKey) {
            return verifiedMac != null && verifiedMac.equals(rememberedKey);
        }

        private byte[] readBefore(DataInputStream in, int size, long deadline) throws IOException {
            byte[] bytes = new byte[size];
            for (int offset = 0; offset < size;) {
                long remaining = deadline - System.nanoTime();
                if (remaining <= 0) throw new SocketTimeoutException();
                socket.setSoTimeout((int) TimeUnit.NANOSECONDS.toMillis(remaining) + 1);
                int read = in.read(bytes, offset, size - offset);
                if (read < 0) throw new EOFException();
                offset += read;
            }
            return bytes;
        }

        void serve(Listener listener) throws IOException, GeneralSecurityException {
            socket.setTcpNoDelay(true);
            socket.setSendBufferSize(256 * 1024);
            DataInputStream in = new DataInputStream(socket.getInputStream());
            byte[] hello = readBefore(in, Pairing.HELLO_SIZE, System.nanoTime() + TimeUnit.SECONDS.toNanos(5));
            Pairing pairing = new Pairing();
            Pairing.validateHello(hello);
            socket.getOutputStream().write(pairing.hello());

            long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5);
            byte[] identity = readBefore(in, 65, deadline);
            int length = Byte.toUnsignedInt(readBefore(in, 1, deadline)[0]);
            if (length < 8 || length > 72) throw new GeneralSecurityException("Invalid proof size");
            channel = pairing.establish(hello, identity, readBefore(in, length, deadline));
            verifiedMac = Base64.getEncoder().encodeToString(identity);

            socket.setSoTimeout(1000);
            long offered = System.nanoTime();
            listener.request(this);
            while (!socket.isClosed()) {
                int first;
                try {
                    first = in.read();
                } catch (SocketTimeoutException timeout) {
                    if (approved) {
                        if (System.nanoTime() - lastSent >= TimeUnit.SECONDS.toNanos(10)) return;
                    } else if (System.nanoTime() - offered >= TimeUnit.SECONDS.toNanos(60)) return;
                    continue;
                }
                if (!approved || first != 0) return; // EOF, unsolicited data or invalid packet size.
                long commandDeadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5);
                byte[] rest = readBefore(in, 3, commandDeadline);
                if (rest[0] != 0 || rest[1] != 0 || rest[2] != 23) return;
                byte[] command = channel.openCommand(readBefore(in, 23, commandDeadline));
                socket.setSoTimeout(1000);
                if (!commands.offer(command)) return; // Bound work from a stalled or flooding peer.
                listener.commandsReady(this);
            }
        }

        byte[] nextCommand() {
            return commands.poll();
        }

        synchronized boolean approve() {
            if (verifiedMac == null || approved || socket.isClosed()) return false;
            lastSent = System.nanoTime();
            approved = true;
            writer = new Thread(this::writeLoop, "WildWebCam-send");
            writer.start();
            return true;
        }

        // Only unsealed video is droppable. A snapshot already queued for another command
        // must survive an IDR, a new profile or temporary network backpressure.
        private void discardFrames() {
            pending.removeIf(packet -> packet[0] != (byte) 0x80);
            queuedFrames = 0;
            needsKey = true;
        }

        synchronized int resetStream() {
            discardFrames();
            formatReady = false;
            return ++generation;
        }

        synchronized void beginStream(int stream, byte[] settings) {
            if (stream != generation || !approved || socket.isClosed()) return;
            snapshot(settings);
            formatReady = true;
        }

        synchronized void snapshot(byte[] settings) {
            if (!approved || socket.isClosed()) return;
            if (pending.size() >= 16) {
                close();
                return;
            }
            pending.add(settings);
            notifyAll();
        }

        synchronized void offer(int stream, Avc.Frame frame) {
            if (!approved || socket.isClosed() || stream != generation || !formatReady) return;
            if (frame.key()) {
                discardFrames();
                needsKey = false;
            }
            if (needsKey) return;
            if (queuedFrames >= 2) {
                discardFrames();
                return;
            }
            pending.add(frame.bytes());
            queuedFrames++;
            notifyAll();
        }

        private synchronized byte[] takePacket() throws InterruptedException {
            while (pending.isEmpty() && !socket.isClosed()) wait();
            if (socket.isClosed()) throw new InterruptedException();
            byte[] packet = pending.removeFirst();
            if (packet[0] != (byte) 0x80) queuedFrames--;
            return packet;
        }

        private void writeLoop() {
            try {
                while (!socket.isClosed()) {
                    byte[] frame = takePacket();
                    socket.getOutputStream().write(channel.seal(frame));
                    lastSent = System.nanoTime();
                }
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            } catch (IOException | GeneralSecurityException ignored) {
                // Closing wakes the read loop and rearms the listener for a new peer.
            } finally {
                close();
            }
        }

        @Override public synchronized void close() {
            try { socket.close(); } catch (IOException ignored) {}
            if (writer != null) writer.interrupt();
            pending.clear();
            commands.clear();
            notifyAll();
        }
    }
}
