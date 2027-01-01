import android.os.Build;
import android.os.IBinder;

/** Read-only check, run as the adb shell user: can this phone share mobile call audio? */
public class Probe {
    public static void main(String[] args) throws Exception {
        System.out.println("model: " + Build.MODEL + ", Android " + Build.VERSION.RELEASE + " (SDK " + Build.VERSION.SDK_INT + ")");
        IBinder binder = (IBinder) Class.forName("android.os.ServiceManager")
                .getMethod("getService", String.class).invoke(null, "audio");
        Object audio = Class.forName("android.media.IAudioService$Stub")
                .getMethod("asInterface", IBinder.class).invoke(null, binder);
        try {
            Object result = audio.getClass().getMethod("isPstnCallAudioInterceptable").invoke(audio);
            System.out.println("call audio interceptable: " + result);
        } catch (NoSuchMethodException e) {
            System.out.println("call audio interceptable: API missing on this phone");
        } catch (java.lang.reflect.InvocationTargetException e) {
            System.out.println("call audio interceptable: refused, " + e.getCause());
        }
    }
}
