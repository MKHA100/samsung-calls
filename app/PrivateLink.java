import android.content.Context;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.IBinder;
import java.io.ByteArrayInputStream;
import java.io.File;
import java.io.IOException;
import java.lang.reflect.Constructor;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.file.Files;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.security.cert.CertificateException;
import java.security.cert.X509Certificate;
import java.util.Base64;
import java.util.List;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;
import javax.net.ssl.KeyManagerFactory;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.TrustManager;
import javax.net.ssl.X509TrustManager;

/**
 * The direct Wi-Fi connection to the Mac, without adb. TLS 1.3, and both sides accept only the exact
 * certificate the other was given while they were joined by adb. Offered on the home network only.
 */
class PrivateLink {
    private final SSLContext tls;
    private final int port;
    private final String name;
    private final ScheduledExecutorService worker = Executors.newSingleThreadScheduledExecutor();
    /** Strangers can hold at most this many unfinished handshakes, each for at most five seconds. */
    private final Semaphore handshakes = new Semaphore(4);
    private InetAddress address;
    private ServerSocket listener;
    private NsdManager announcer;
    private NsdManager.RegistrationListener announcement;

    private PrivateLink(SSLContext tls, int port, String name) {
        this.tls = tls;
        this.port = port;
        this.name = name;
    }

    /** Reads the file the Mac left and deletes it, so the phone's key only stays in memory. */
    static PrivateLink load(String path) throws Exception {
        File file = new File(path);
        List<String> lines;
        try {
            lines = Files.readAllLines(file.toPath());
        } finally {
            file.delete();
        }
        char[] password = lines.get(0).toCharArray();
        byte[] mac = Base64.getDecoder().decode(lines.get(2));
        KeyStore store = KeyStore.getInstance("PKCS12");
        store.load(new ByteArrayInputStream(Base64.getDecoder().decode(lines.get(1))), password);
        KeyManagerFactory keys = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm());
        keys.init(store, password);
        X509TrustManager onlyTheMac = new X509TrustManager() {
            @Override public void checkClientTrusted(X509Certificate[] chain, String type) throws CertificateException {
                if (chain.length == 0 || !MessageDigest.isEqual(chain[0].getEncoded(), mac)) throw new CertificateException("not the Mac");
            }

            @Override public void checkServerTrusted(X509Certificate[] chain, String type) throws CertificateException {
                throw new CertificateException("never used as a client");
            }

            @Override public X509Certificate[] getAcceptedIssuers() {
                return new X509Certificate[0];
            }
        };
        SSLContext tls = SSLContext.getInstance("TLS");
        tls.init(keys.getKeyManagers(), new TrustManager[] {onlyTheMac}, null);
        return new PrivateLink(tls, Integer.parseInt(lines.get(3)), lines.get(4));
    }

    /** Starts, moves or stops listening to match the current network. */
    void refresh() {
        worker.execute(() -> update(1));
    }

    private void update(int attempt) {
        InetAddress wifi = CallServer.wifiAddress;
        String network = wifi == null ? "" : CallServer.networkName();
        boolean atHome = !network.isEmpty() && network.equals(CallServer.home);
        try {
            if (atHome && wifi.equals(address)) return;
            close();
            if (atHome) {
                // Bound to the Wi-Fi address, so it is never reachable over mobile data.
                ServerSocket socket = new ServerSocket(port, 8, wifi);
                listener = socket;
                address = wifi;
                new Thread(() -> accept(socket)).start();
                CallServer.note("private link open");
                announce();
                return;
            }
        } catch (Exception e) {
            CallServer.note("private link failed: " + e);
            if (address != null) return; // Only announcing failed. The Mac remembers the address.
        }
        if (wifi == null || CallServer.home == null) return;
        if (!atHome && !network.isEmpty()) {
            CallServer.note("private link closed: this is not the home network");
            return;
        }
        // The network name can lag behind the connection, and opening can fail briefly. Slow down to once a minute.
        if (attempt == 1) CallServer.note("private link waiting: " + (atHome ? "could not open" : "no network name yet"));
        worker.schedule(() -> update(attempt + 1), Math.min(60, attempt * 2), TimeUnit.SECONDS);
    }

    private void close() {
        address = null;
        if (listener == null) return;
        try {
            listener.close();
        } catch (IOException e) {
            // Nothing more to do.
        }
        listener = null;
        CallServer.note("private link closed");
        try {
            if (announcement != null) announcer.unregisterService(announcement);
        } catch (RuntimeException e) {
            // It was never registered.
        }
        announcement = null;
    }

    private void accept(ServerSocket socket) {
        while (!socket.isClosed()) {
            try {
                Socket plain = socket.accept();
                if (!handshakes.tryAcquire()) {
                    plain.close();
                    continue;
                }
                new Thread(() -> greet(plain)).start();
            } catch (IOException e) {
                // Closed by refresh(), or a visitor left early.
            }
        }
    }

    /** Ends the connection for both sides at once. close() alone leaves a thread that is reading, and the visitor, waiting. */
    private static void hangUp(Socket socket) {
        try {
            socket.shutdownInput();
            socket.shutdownOutput();
        } catch (IOException e) {
            // Already closed.
        }
    }

    private void greet(Socket plain) {
        SSLSocket secure = null;
        // One deadline for the whole handshake, so sending it a byte at a time does not help.
        Thread deadline = new Thread(() -> {
            try {
                Thread.sleep(5000);
                hangUp(plain);
            } catch (InterruptedException e) {
                // Finished in time.
            }
        });
        try {
            plain.setTcpNoDelay(true);
            plain.setSoTimeout(5000);
            deadline.start();
            secure = (SSLSocket) tls.getSocketFactory().createSocket(plain, null, port, true);
            secure.setUseClientMode(false);
            secure.setNeedClientAuth(true);
            secure.setEnabledProtocols(new String[] {"TLSv1.3"});
            secure.startHandshake();
            deadline.interrupt();
            secure.setSoTimeout(20000);
        } catch (IOException | RuntimeException e) {
            CallServer.note("refused a stranger");
            secure = null;
        } finally {
            deadline.interrupt();
            handshakes.release();
        }
        try {
            if (secure != null) {
                CallServer.serve("private", secure.getInputStream(), secure.getOutputStream(), () -> hangUp(plain));
            }
            plain.close();
        } catch (IOException e) {
            // Already closed.
        }
    }

    /** Lets the Mac find the phone when its address changes. The name says nothing about the owner. */
    private void announce() throws Exception {
        if (announcer == null) {
            IBinder binder = (IBinder) Class.forName("android.os.ServiceManager")
                    .getMethod("getService", String.class).invoke(null, "servicediscovery");
            Object service = Class.forName("android.net.nsd.INsdManager$Stub")
                    .getMethod("asInterface", IBinder.class).invoke(null, binder);
            Constructor<NsdManager> constructor = NsdManager.class
                    .getDeclaredConstructor(Context.class, Class.forName("android.net.nsd.INsdManager"));
            constructor.setAccessible(true);
            announcer = constructor.newInstance(CallServer.context, service);
        }
        NsdServiceInfo info = new NsdServiceInfo();
        info.setServiceName(name);
        info.setServiceType("_mac-calls._tcp");
        info.setPort(port);
        announcement = new NsdManager.RegistrationListener() {
            @Override public void onServiceRegistered(NsdServiceInfo service) {
                // Renamed to "name (2)" if another device already uses the name. The Mac accepts that too.
                CallServer.note("announced" + (name.equals(service.getServiceName()) ? "" : " under a changed name"));
            }

            @Override public void onRegistrationFailed(NsdServiceInfo service, int error) {
                CallServer.note("announcing failed: " + error);
                worker.schedule(() -> {
                    if (address == null || announcement != this) return;
                    try {
                        announce();
                    } catch (Exception e) {
                        CallServer.note("announcing failed: " + e);
                    }
                }, 30, TimeUnit.SECONDS);
            }

            @Override public void onServiceUnregistered(NsdServiceInfo service) { }

            @Override public void onUnregistrationFailed(NsdServiceInfo service, int error) { }
        };
        announcer.registerService(info, NsdManager.PROTOCOL_DNS_SD, announcement);
    }
}
