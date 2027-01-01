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
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.os.Looper;
import android.os.Process;
import java.io.BufferedReader;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStreamReader;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.InvocationTargetException;

/**
 * Runs on the phone as the adb shell user and bridges mobile call audio to the Mac.
 * Frames in both directions: 1 byte type, 4 byte length, payload.
 * 'A' = 16 kHz mono 16-bit little-endian audio, 'S' = status text, 'C' = command text.
 */
public class CallServer {
    static final String SOCKET = "samsung-calls";
    static final String SHELL = "com.android.shell";
    static final int RATE = 16000;
    static final int FRAME = RATE / 50 * 2; // 20 ms

    static AudioManager audio;
    static DataOutputStream out;
    static volatile boolean connected = true;
    static volatile boolean inCall;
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
        try {
            synchronized (out) {
                out.writeByte(type);
                out.writeInt(length);
                out.write(data, 0, length);
                out.flush();
            }
        } catch (IOException e) {
            connected = false;
        }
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

    static void playCallerAudio() {
        AudioRecord record = null;
        try {
            record = openCallerAudio();
            record.startRecording();
            status("caller audio: open (state " + record.getState() + ")");
            byte[] buffer = new byte[FRAME];
            int frames = 0;
            int loudest = 0;
            while (inCall && connected) {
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
     * Media audio aimed explicitly at the phone line uses the "in-call music" route. Android's own
     * getCallUplinkInjectionAudioTrack picks the "voice_tx" route, which the A52 never sends to the caller.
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
            return number.isEmpty() ? "unknown number" : number;
        } catch (IOException e) {
            return "unknown number";
        }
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

    static void watchCalls() {
        int state = callState();
        boolean ringing = false;
        status(state == -1 ? "WARNING: ringing cannot be detected" : "IDLE");
        while (connected) {
            boolean active = audio.getMode() == AudioManager.MODE_IN_CALL;
            if (state != -1) state = callState();
            if (active && !inCall) {
                inCall = true;
                status("CALL ACTIVE");
                openUplink();
                new Thread(CallServer::playCallerAudio).start();
            } else if (!active && inCall) {
                inCall = false;
                AudioTrack track = uplink;
                uplink = null;
                if (track != null) track.release();
                audio.setMicrophoneMute(false);
                status("IDLE");
            }
            if (state == 1 && !ringing) {
                status("RINGING " + callerNumber());
            } else if (state == 0 && ringing && !active) {
                status("Stopped ringing");
            }
            ringing = state == 1;
            try {
                Thread.sleep(200);
            } catch (InterruptedException e) {
                return;
            }
        }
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
                if (key != null) new ProcessBuilder("input", "keyevent", key).start();
            }
        }
    }

    public static void main(String[] args) throws Exception {
        Looper.prepareMainLooper();
        Constructor<AudioManager> constructor = AudioManager.class.getDeclaredConstructor(Context.class);
        constructor.setAccessible(true);
        audio = constructor.newInstance(createContext());

        LocalServerSocket server = new LocalServerSocket(SOCKET);
        System.out.println("READY line=" + (phoneLine() != null));
        LocalSocket socket = server.accept();
        // Only adb may connect: other apps on the phone must not reach call audio.
        int uid = socket.getPeerCredentials().getUid();
        if (uid != Process.myUid() && uid != 0) {
            System.out.println("Rejected connection from uid " + uid);
            System.exit(1);
        }
        server.close();
        out = new DataOutputStream(socket.getOutputStream());
        new Thread(CallServer::watchCalls).start();
        try {
            handleCommands(new DataInputStream(socket.getInputStream()));
        } catch (IOException e) {
            // Mac disconnected.
        }
        if (inCall) audio.setMicrophoneMute(false);
        System.exit(0);
    }
}
