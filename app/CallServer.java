import android.app.Application;
import android.content.AttributionSource;
import android.content.Context;
import android.content.ContextWrapper;
import android.content.pm.ApplicationInfo;
import android.media.AudioAttributes;
import android.media.AudioDeviceInfo;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.media.AudioTrack;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.Process;
import android.telephony.TelephonyCallback;
import android.telephony.TelephonyManager;
import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.BufferedReader;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.InvocationTargetException;
import java.net.Inet4Address;
import java.net.InetAddress;

/**
 * Runs on the phone as the adb shell user and bridges mobile call audio to the Mac.
 * It keeps running while the Mac is away. Android notifies it about calls and Wi-Fi, so it sleeps when nothing happens.
 * Frames in both directions: 1 byte type, 4 byte length, payload.
 * 'A' = 16 kHz mono 16-bit little-endian audio, 'S' = status text, 'C' = command text.
 */
public class CallServer {
    static final String SHELL = "com.android.shell";
    static final int RATE = 16000;
    static final int FRAME = RATE / 50 * 2; // 20 ms

    static AudioManager audio;
    static Context context;
    static Handler main;
    /** Disconnects the current Mac, or null when there is none. */
    static volatile Runnable client;
    static String version;
    static volatile DataOutputStream out;
    static volatile boolean inCall;
    static volatile boolean bridged;
    /** Changes with every bridge, so an old audio thread cannot carry on in a new one. */
    static volatile int bridgeId;
    static volatile AudioTrack uplink;

    static class ShellContext extends ContextWrapper {
        ShellContext(Context base) { super(base); }
        @Override public String getPackageName() { return SHELL; }
        @Override public String getOpPackageName() { return SHELL; }
        @Override public Context getApplicationContext() { return this; }
        @Override public AttributionSource getAttributionSource() {
            return new AttributionSource.Builder(Process.myUid()).setPackageName(SHELL).build();
        }
    }

    static void set(Class<?> cls, Object target, String name, Object value) throws Exception {
        Field field = cls.getDeclaredField(name);
        field.setAccessible(true);
        field.set(target, value);
    }

    /** A bare app_process has no app identity, which the audio classes need. */
    static Context createContext() throws Exception {
        Class<?> threadClass = Class.forName("android.app.ActivityThread");
        Constructor<?> constructor = threadClass.getDeclaredConstructor();
        constructor.setAccessible(true);
        Object thread = constructor.newInstance();
        set(threadClass, null, "sCurrentActivityThread", thread);
        set(threadClass, thread, "mSystemThread", true);
        Context context = new ShellContext((Context) threadClass.getDeclaredMethod("getSystemContext").invoke(thread));

        Class<?> bindClass = Class.forName("android.app.ActivityThread$AppBindData");
        Constructor<?> bindConstructor = bindClass.getDeclaredConstructor();
        bindConstructor.setAccessible(true);
        Object bind = bindConstructor.newInstance();
        ApplicationInfo info = new ApplicationInfo();
        info.packageName = SHELL;
        set(bindClass, bind, "appInfo", info);
        set(threadClass, thread, "mBoundApplication", bind);

        Application app = new Application();
        set(ContextWrapper.class, app, "mBase", context);
        set(threadClass, thread, "mInitialApplication", app);
        return context;
    }

    static AudioRecord openCallerAudio() throws Exception {
        AudioFormat format = new AudioFormat.Builder()
                .setSampleRate(RATE)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                .build();
        try {
            return (AudioRecord) AudioManager.class
                    .getMethod("getCallDownlinkExtractionAudioRecord", AudioFormat.class).invoke(audio, format);
        } catch (InvocationTargetException e) {
            throw e.getCause() instanceof Exception ? (Exception) e.getCause() : e;
        }
    }

    static void send(char type, byte[] data, int length) {
        DataOutputStream stream = out;
        if (stream == null) return;
        try {
            synchronized (stream) {
                stream.writeByte(type);
                stream.writeInt(length);
                stream.write(data, 0, length);
                stream.flush();
            }
        } catch (IOException e) {
            // The reading side notices the same failure and cleans up.
        }
    }

    static void note(String text) {
        System.out.println(new java.text.SimpleDateFormat("MM-dd HH:mm:ss").format(new java.util.Date()) + " " + text);
    }

    static void status(String text) {
        byte[] data = text.getBytes();
        send('S', data, data.length);
    }

    static int peak(byte[] data, int length) {
        int peak = 0;
        for (int i = 0; i + 1 < length; i += 2) {
            peak = Math.max(peak, Math.abs((short) ((data[i] & 0xff) | (data[i + 1] << 8))));
        }
        return peak;
    }

    static void playCallerAudio(int id) {
        AudioRecord record = null;
        try {
            record = openCallerAudio();
            record.startRecording();
            status("caller audio: open (state " + record.getState() + ")");
            byte[] buffer = new byte[FRAME];
            int frames = 0;
            int loudest = 0;
            while (bridged && bridgeId == id) {
                int count = record.read(buffer, 0, buffer.length);
                if (count <= 0) {
                    status("caller audio: read error " + count);
                    break;
                }
                send('A', buffer, count);
                loudest = Math.max(loudest, peak(buffer, count));
                if (++frames % 250 == 0) {
                    status("caller level " + loudest);
                    reportUplink();
                    loudest = 0;
                }
            }
        } catch (Exception e) {
            status("caller audio: FAILED " + e);
        } finally {
            if (record != null) record.release();
        }
    }

    static AudioDeviceInfo phoneLine() {
        for (AudioDeviceInfo device : audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
            if (device.getType() == AudioDeviceInfo.TYPE_TELEPHONY) return device;
        }
        return null;
    }

    /**
     * Media audio aimed explicitly at the phone line uses the A52's "in-call music" route, which is known to work.
     * Android's own getCallUplinkInjectionAudioTrack picks a different route, "voice_tx".
     */
    static void openUplink() {
        try {
            AudioDeviceInfo line = phoneLine();
            if (line == null) throw new IOException("no phone line output");
            AudioFormat format = new AudioFormat.Builder().setSampleRate(RATE)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build();
            AudioTrack track = new AudioTrack.Builder()
                    .setAudioAttributes(new AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(FRAME * 10)
                    .build();
            boolean chosen = track.setPreferredDevice(line);
            track.play();
            uplink = track;
            status("your audio: open (line chosen " + chosen + ")");
        } catch (Exception e) {
            status("your audio: FAILED " + e);
        }
    }

    static void reportUplink() {
        AudioTrack track = uplink;
        try {
            if (track == null) return;
            AudioDeviceInfo device = track.getRoutedDevice();
            status("your audio: played " + track.getPlaybackHeadPosition() / RATE + " s, route type "
                    + (device == null ? "none" : device.getType()) + " (want 18), phone mic muted " + audio.isMicrophoneMute());
        } catch (IllegalStateException e) {
            // The call just ended.
        }
    }

    static String callerNumber() {
        try {
            java.lang.Process dump = new ProcessBuilder("dumpsys", "telephony.registry").start();
            BufferedReader reader = new BufferedReader(new InputStreamReader(dump.getInputStream()));
            String number = "";
            for (String line; (line = reader.readLine()) != null; ) {
                int at = line.indexOf("mCallIncomingNumber=");
                if (at >= 0 && number.isEmpty()) number = line.substring(at + 20).trim();
            }
            return number;
        } catch (IOException e) {
            return "";
        }
    }

    /** Name saved in the phone's contacts, or empty. */
    static String contactName(String number) {
        if (!number.matches("\\+?[0-9]+")) return "";
        try {
            java.lang.Process query = new ProcessBuilder("content", "query", "--uri",
                    "content://com.android.contacts/phone_lookup/" + number.replace("+", "%2B"),
                    "--projection", "display_name").start();
            BufferedReader reader = new BufferedReader(new InputStreamReader(query.getInputStream()));
            String name = "";
            for (String line; (line = reader.readLine()) != null; ) {
                int at = line.indexOf("display_name=");
                if (at < 0 || !name.isEmpty()) continue;
                // The A52 adds ", number=..." even though only the name is requested.
                int extra = line.lastIndexOf(", number=");
                name = line.substring(at + 13, extra > at ? extra : line.length()).trim();
            }
            return name.equals("NULL") ? "" : name;
        } catch (IOException e) {
            return "";
        }
    }

    /** Sends all contacts with numbers as "CONTACTS" messages, one "name TAB number" per line, then "CONTACTS END". */
    static void sendContacts() {
        java.util.Set<String> seen = new java.util.HashSet<>();
        try {
            java.lang.Process query = new ProcessBuilder("content", "query", "--uri",
                    "content://com.android.contacts/data/phones", "--projection", "display_name:data1").start();
            BufferedReader reader = new BufferedReader(new InputStreamReader(query.getInputStream()));
            StringBuilder batch = new StringBuilder("CONTACTS");
            for (String line; (line = reader.readLine()) != null; ) {
                int name = line.indexOf("display_name=");
                int number = line.lastIndexOf(", data1=");
                if (name < 0 || number < name) continue;
                String digits = line.substring(number + 8).replaceAll("[^+0-9]", "");
                String entry = line.substring(name + 13, number) + '\t' + digits;
                if (!seen.add(entry)) continue;
                batch.append('\n').append(entry);
                if (batch.length() > 8000) {
                    status(batch.toString());
                    batch = new StringBuilder("CONTACTS");
                }
            }
            status(batch.toString());
        } catch (IOException e) {
            // Whatever was sent so far still works.
        }
        status("CONTACTS END");
    }

    /** Sends the latest calls as "RECENTS", then one "number TAB millis TAB seconds TAB type TAB name" per line. */
    static void sendRecents() {
        StringBuilder text = new StringBuilder("RECENTS");
        try {
            java.lang.Process query = new ProcessBuilder("content", "query", "--uri", "content://call_log/calls",
                    "--projection", "number:date:duration:type:name", "--sort", "date DESC").start();
            BufferedReader reader = new BufferedReader(new InputStreamReader(query.getInputStream()));
            java.util.regex.Pattern row = java.util.regex.Pattern.compile(
                    "^Row: \\d+ number=(.*?), date=(\\d+), duration=(\\d+), type=(\\d+), name=(.*)$");
            int count = 0;
            for (String line; count < 200 && (line = reader.readLine()) != null; ) {
                java.util.regex.Matcher match = row.matcher(line);
                if (!match.matches()) continue;
                count++;
                text.append('\n').append(match.group(1)).append('\t').append(match.group(2)).append('\t')
                        .append(match.group(3)).append('\t').append(match.group(4)).append('\t')
                        .append(match.group(5).equals("NULL") ? "" : match.group(5));
            }
            query.destroy();
        } catch (IOException e) {
            // An empty list is shown.
        }
        status(text.toString());
    }

    static void dial(String number) throws IOException {
        // Plain numbers only: codes with * or # can change phone settings.
        if (!number.matches("\\+?[0-9]{3,15}")) {
            status("DIAL FAILED");
            return;
        }
        new ProcessBuilder("am", "start", "-a", "android.intent.action.CALL", "-d", "tel:" + number).start();
    }

    static Object telecom;

    /** 0 = idle, 1 = ringing, 2 = in a call. The audio mode does not show ringing on the A52. */
    static int callState() {
        try {
            if (telecom == null) {
                Object binder = Class.forName("android.os.ServiceManager")
                        .getMethod("getService", String.class).invoke(null, "telecom");
                telecom = Class.forName("com.android.internal.telecom.ITelecomService$Stub")
                        .getMethod("asInterface", android.os.IBinder.class).invoke(null, binder);
            }
            return (Integer) telecom.getClass().getMethod("getCallStateUsingPackage", String.class, String.class)
                    .invoke(telecom, SHELL, null);
        } catch (InvocationTargetException e) {
            status("call state error: " + e.getCause());
        } catch (Exception e) {
            status("call state error: " + e);
        }
        return -1;
    }

    /** Call audio is only touched once the Mac asks, so calls answered on the phone stay private. */
    static synchronized void startBridge() {
        if (!inCall || bridged) return;
        bridged = true;
        openUplink();
        int id = ++bridgeId;
        new Thread(() -> playCallerAudio(id)).start();
    }

    static synchronized void stopBridge() {
        if (!bridged) return;
        bridged = false;
        AudioTrack track = uplink;
        uplink = null;
        if (track != null) track.release();
        audio.setMicrophoneMute(false);
    }

    /** The state last sent to the Mac. */
    static String told = "";

    /** Tells the Mac when the call state changes. Runs on the main thread. */
    static void checkCall() {
        main.removeCallbacks(CHECK);
        int state = callState();
        boolean active = audio.getMode() == AudioManager.MODE_IN_CALL;
        inCall = active;
        if (!active) stopBridge();
        // Only while a call exists, look again: audio can start or stop slightly after the call does.
        if (active || state > 0) main.postDelayed(CHECK, 500);

        String now = active ? "CALL ACTIVE" : state == 1 ? "RINGING" : state == 2 ? told : "IDLE";
        if (now.equals(told) || out == null) return;
        told = now;
        if (!now.equals("RINGING")) {
            status(now);
            return;
        }
        String number = callerNumber();
        // Show the number at once; the name follows when the lookup finishes.
        status("RINGING " + number);
        new Thread(() -> {
            String name = contactName(number);
            if (!name.isEmpty()) status("NAME " + name);
        }).start();
    }

    static final Runnable CHECK = CallServer::checkCall;

    static class CallBell extends TelephonyCallback implements TelephonyCallback.CallStateListener {
        @Override public void onCallStateChanged(int state) {
            note("call state " + state);
            checkCall();
            // The rest of Android can lag a moment behind this notification.
            main.postDelayed(CallServer::checkCall, 300);
        }
    }

    /** Asks Android to notify us about calls, on every active SIM. */
    static void watchCalls() throws Exception {
        Class<?> services = Class.forName("android.os.TelephonyServiceManager");
        Class.forName("android.telephony.TelephonyFrameworkInitializer").getMethod("setTelephonyServiceManager", services)
                .invoke(null, services.getConstructor().newInstance());
        Constructor<TelephonyManager> constructor = TelephonyManager.class.getDeclaredConstructor(Context.class);
        constructor.setAccessible(true);
        TelephonyManager telephony = constructor.newInstance(context);
        int[] sims = {};
        try {
            Class<?> cls = Class.forName("android.telephony.SubscriptionManager");
            Constructor<?> manager = cls.getDeclaredConstructor(Context.class);
            manager.setAccessible(true);
            sims = (int[]) cls.getMethod("getActiveSubscriptionIdList").invoke(manager.newInstance(context));
        } catch (ReflectiveOperationException e) {
            note("SIM list unavailable, watching the default SIM: " + e);
        }
        if (sims.length == 0) telephony.registerTelephonyCallback(main::post, new CallBell());
        for (int sim : sims) telephony.createForSubscriptionId(sim).registerTelephonyCallback(main::post, new CallBell());
        audio.addOnModeChangedListener(main::post, mode -> checkCall());
        note("watching calls, SIMs: " + sims.length);
    }

    /** The only Wi-Fi network where the private link is offered, or null. Set by the Mac. */
    static volatile String home;
    /** Whether to turn Wireless debugging back on when the home network returns. */
    static volatile boolean keepDebugging;
    static volatile InetAddress wifiAddress;
    static PrivateLink privateLink;

    static String networkName() {
        for (String line : run("cmd", "wifi", "status").split("\n")) {
            if (line.startsWith("Wifi is connected to \"") && line.endsWith("\"")) return line.substring(22, line.length() - 1);
        }
        return "";
    }

    static String run(String... command) {
        try {
            BufferedReader reader = new BufferedReader(new InputStreamReader(new ProcessBuilder(command).start().getInputStream()));
            StringBuilder text = new StringBuilder();
            for (String line; (line = reader.readLine()) != null; ) text.append(line).append('\n');
            return text.toString();
        } catch (IOException e) {
            return "";
        }
    }

    static boolean atHome() {
        String name = home;
        return name != null && name.equals(networkName());
    }

    /**
     * Android turns Wireless debugging off when Wi-Fi drops and never turns it back on. This only runs after
     * a reconnection, so turning it off by hand is respected until then.
     */
    static void restoreDebugging() {
        try {
            for (int attempt = 1; attempt <= 3; attempt++) {
                Thread.sleep(2000);
                if (!atHome()) {
                    note("not on the home network, leaving debugging alone");
                    return;
                }
                if (run("settings", "get", "global", "adb_wifi_enabled").trim().equals("1")) return;
                note("home Wi-Fi is back, turning debugging on");
                run("settings", "put", "global", "adb_wifi_enabled", "1");
                // Android switches it straight off again on networks not marked "always allow".
                Thread.sleep(8000);
            }
        } catch (InterruptedException e) {
            // Not interrupted in practice.
        }
    }

    /** Asks Android to notify us when Wi-Fi drops and returns. */
    static void watchWifi() throws Exception {
        IBinder binder = (IBinder) Class.forName("android.os.ServiceManager")
                .getMethod("getService", String.class).invoke(null, "connectivity");
        Object service = Class.forName("android.net.IConnectivityManager$Stub")
                .getMethod("asInterface", IBinder.class).invoke(null, binder);
        Constructor<ConnectivityManager> constructor = ConnectivityManager.class
                .getDeclaredConstructor(Context.class, Class.forName("android.net.IConnectivityManager"));
        constructor.setAccessible(true);
        NetworkRequest wifi = new NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build();
        constructor.newInstance(context, service).registerNetworkCallback(wifi, new ConnectivityManager.NetworkCallback() {
            private Network last;

            @Override public void onAvailable(Network network) {
                // The first notification only reports the network we started on.
                boolean reconnected = last != null && !last.equals(network);
                last = network;
                note("Wi-Fi connected");
                if (reconnected && keepDebugging) new Thread(CallServer::restoreDebugging).start();
            }

            @Override public void onLinkPropertiesChanged(Network network, LinkProperties properties) {
                if (!network.equals(last)) return;
                for (LinkAddress address : properties.getLinkAddresses()) {
                    if (address.getAddress() instanceof Inet4Address) wifiAddress = address.getAddress();
                }
                if (privateLink != null) privateLink.refresh();
            }

            @Override public void onLost(Network network) {
                note("Wi-Fi lost");
                // When moving between access points, the old one can be reported lost after the new one connects.
                if (!network.equals(last)) return;
                wifiAddress = null;
                if (privateLink != null) privateLink.refresh();
            }
        });
    }

    static void handleCommands(DataInputStream in) throws IOException {
        while (true) {
            int type = in.readUnsignedByte();
            int length = in.readInt();
            if (length < 0 || length > 65536) throw new IOException("bad frame length " + length);
            byte[] data = new byte[length];
            in.readFully(data);
            if (type == 'A') {
                AudioTrack track = uplink;
                try {
                    // Dropping audio when full keeps the delay from growing.
                    if (track != null) track.write(data, 0, length, AudioTrack.WRITE_NON_BLOCKING);
                } catch (IllegalStateException e) {
                    // The call ended while this frame was in flight.
                }
            } else if (type == 'C') {
                String command = new String(data);
                String key = command.equals("answer") ? "KEYCODE_CALL" : command.equals("hangup") ? "KEYCODE_ENDCALL" : null;
                if (command.equals("mute") || command.equals("unmute")) {
                    audio.setMicrophoneMute(command.equals("mute"));
                    status("phone mic muted: " + audio.isMicrophoneMute());
                }
                if (command.equals("recents")) new Thread(CallServer::sendRecents).start();
                if (command.equals("contacts")) new Thread(CallServer::sendContacts).start();
                if (command.startsWith("dial ")) dial(command.substring(5));
                if (command.startsWith("home ")) {
                    home = command.length() > 5 ? command.substring(5) : null;
                    if (privateLink != null) privateLink.refresh();
                }
                if (command.equals("ping")) status("PONG");
                if (command.equals("network")) new Thread(() -> status("NETWORK " + networkName())).start();
                if (command.equals("keepdebugging on")) keepDebugging = true;
                if (command.equals("keepdebugging off")) keepDebugging = false;
                if (command.equals("debugging on") || command.equals("debugging off")) {
                    run("settings", "put", "global", "adb_wifi_enabled", command.endsWith("on") ? "1" : "0");
                    note(command);
                }
                if (command.equals("bridge")) startBridge();
                if (command.equals("unbridge")) stopBridge();
                if (key != null) new ProcessBuilder("input", "keyevent", key).start();
            }
        }
    }

    /** Talks to one Mac until it leaves, replacing any earlier connection. Reading must time out after 20 seconds. */
    static void serve(String kind, InputStream in, OutputStream output, Runnable stop) {
        Runnable old;
        synchronized (CallServer.class) {
            old = client;
            client = stop;
            out = null;
            stopBridge();
        }
        if (old != null) old.run();
        try {
            DataOutputStream stream = new DataOutputStream(new BufferedOutputStream(output, 4096));
            byte[] hello = ("HELLO " + version).getBytes();
            stream.writeByte('S');
            stream.writeInt(hello.length);
            stream.write(hello);
            stream.flush();
            synchronized (CallServer.class) {
                if (client != stop) return;
                out = stream;
            }
            note("Mac connected (" + kind + ")");
            main.post(() -> {
                told = "";
                checkCall();
            });
            // The Mac says "ping" every 5 seconds. Silence means it is gone, even if Wi-Fi dropped
            // too suddenly for the connection to close.
            handleCommands(new DataInputStream(new BufferedInputStream(in, 4096)));
        } catch (IOException e) {
            // The Mac disconnected, went silent, or was replaced by a newer connection.
        } finally {
            synchronized (CallServer.class) {
                if (client == stop) {
                    client = null;
                    out = null;
                    stopBridge();
                    note("Mac gone (" + kind + ")");
                }
            }
        }
    }

    /** Connections through adb, used to start up and as a fallback. */
    static void acceptMacs(LocalServerSocket server) {
        while (true) {
            try {
                LocalSocket socket = server.accept();
                // Only adb may connect: other apps on the phone must not reach call audio.
                int uid = socket.getPeerCredentials().getUid();
                if (uid != Process.myUid() && uid != 0) {
                    note("rejected uid " + uid);
                    socket.close();
                    continue;
                }
                socket.setSoTimeout(20000);
                new Thread(() -> {
                    try {
                        serve("debugging", socket.getInputStream(), socket.getOutputStream(), () -> {
                            try {
                                // Unlike close(), this also wakes the thread that is reading.
                                socket.shutdownInput();
                            } catch (IOException e) {
                                // Already closed.
                            }
                        });
                        socket.close();
                    } catch (IOException e) {
                        // Already closed.
                    }
                }).start();
            } catch (IOException e) {
                note("accept failed: " + e);
            }
        }
    }

    public static void main(String[] args) throws Exception {
        // Fails here if this version is already running.
        version = args[0];
        LocalServerSocket server = new LocalServerSocket(version);
        Looper.prepareMainLooper();
        main = new Handler(Looper.getMainLooper());
        context = createContext();
        Constructor<AudioManager> constructor = AudioManager.class.getDeclaredConstructor(Context.class);
        constructor.setAccessible(true);
        audio = constructor.newInstance(context);
        try {
            privateLink = PrivateLink.load(args[1]);
        } catch (Exception e) {
            note("private link unavailable: " + e);
        }
        watchCalls();
        watchWifi();
        note("ready, phone line: " + (phoneLine() != null));
        new Thread(() -> acceptMacs(server)).start();
        Looper.loop();
    }
}
