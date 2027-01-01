<img src="app/logo.png" width="96" alt="Logo: a laptop showing a sound wave">

# Samsung Calls

Take and make normal SIM calls from your Mac, using the Mac's own microphone and speakers. It works over your home Wi-Fi, with no root, no account and no cloud server.

- Popup for incoming calls, with the contact's name
- Recents, Contacts and a Keypad in a normal Mac window
- Mute, in-call keypad, and moving a call between the Mac and the phone
- Encrypted connection that comes back by itself when the phone rejoins Wi-Fi

> **Tested on one phone only:** a Galaxy A52 with Android 14, and a MacBook Air (Apple silicon) on macOS 26. Other phones may not work, because it depends on how the manufacturer routes call audio. Reports are welcome in Issues.

This is an independent hobby project. It is not made, endorsed or supported by Samsung. Do not rely on it for emergency calls.

## What you need

- A Mac with macOS 15 or later. The download is for Apple silicon.
- A phone with Android 12 or later, on the same Wi-Fi as the Mac
- A USB cable for the first setup
- `adb`, Google's tool for talking to Android phones: `brew install --cask android-platform-tools`. The one that comes with Android Studio also works.

## Install

1. Download `Samsung-Calls.zip` from [Releases](../../releases), unzip it, and move the app to Applications. Or [build it yourself](#build-it-yourself).
2. Open it. macOS blocks it the first time because it is not signed with a paid Apple developer account. Go to **System Settings → Privacy & Security** and click **Open Anyway**.
3. Allow **Microphone** and **Local Network** when asked.

## Set up the phone

1. Go to **Settings → About phone → Software information** and tap **Build number** seven times. This shows **Developer options**.
2. In **Developer options**, turn on **USB debugging**.
3. Connect the phone by USB. Tap **Always allow from this computer**, then **Allow**.
4. The app should show the phone as connected. With the phone on your home Wi-Fi, click the phone icon in the Mac's menu bar and choose **Use Private Link on This Wi-Fi**.
5. Unplug the cable. The app reconnects over Wi-Fi.

Keep **USB debugging** on. Turning it off can stop the helper on the phone.

**After the phone restarts**, the helper is gone. Connect the cable once to start it again. If you have paired the Mac under **Wireless debugging**, turning that on works too.

## If something is wrong

| Problem | Try |
|---|---|
| "adb is not installed" | Install it as above, then choose **Connect Now** in the menu bar |
| "Phone not found" | Check both are on the same Wi-Fi. If the phone restarted, connect the cable once |
| "Allow debugging on your phone" | Unlock the phone and accept the message |
| Never connects over Wi-Fi | Check **System Settings → Privacy & Security → Local Network**. Guest networks often block devices from seeing each other |
| Connected, but no sound | Your phone may not support this audio route. Please open an issue with the phone model and the log |

The log is at `~/Library/Logs/SamsungCalls.log`. Phone numbers in it are masked, but check it before you post it.

## Security and privacy

- Calls, contacts and history go directly between the phone and the Mac. Nothing is sent to a server.
- The private link uses TLS 1.3. Each side only accepts the other's certificate, and new keys are made each time the helper starts.
- The phone only offers the link on the Wi-Fi network you chose. It recognises that network by name.
- Contacts and history are kept in memory on the Mac, not saved.
- The app does not record calls.
- USB debugging gives a computer you approve broad access to your phone. Only approve computers you trust.
- The security has been tested by the author but not independently reviewed.

## Remove it

1. Choose **Quit Samsung Calls** and delete the app.
2. With the phone connected by USB, run:
   ```sh
   adb shell "pkill -f '[C]allServer'; rm -f /data/local/tmp/samsung-calls*"
   ```
3. Delete `~/Library/Application Support/Samsung Calls`.
4. Turn off **USB debugging** if you do not use it for anything else.

## Build it yourself

You need Xcode's command line tools, a JDK, and the Android SDK with one platform and its build-tools (easiest through Android Studio).

```sh
git clone https://github.com/MKHA100/samsung-calls.git
cd samsung-calls
app/build.sh
open "app/build/Samsung Calls.app"
```

If your SDK is not in `~/Library/Android/sdk`, set `ANDROID_HOME`. When building, quit the app first: the script replaces the `build` folder.

## How it works

A small Java helper runs on the phone with the same access as `adb shell`. Android lets that user capture the caller's voice and play sound into the call. The helper sends the audio to the Mac app, which plays it and sends your voice back.

The two find each other with Bonjour: the phone announces itself and the Mac listens. Nothing keeps checking for calls either. Android notifies the helper, like a doorbell, and the helper tells the Mac.

- [Architecture](docs/architecture.md): how they connect and what happens when a call arrives, with diagrams
- [How it was built](docs/how-it-was-built.md): the whole process, step by step

| Folder | What it is |
|---|---|
| `app/` | The Mac app and the phone helper |
| `wifi/` | The first working version, a Terminal program |

## License

[MIT](LICENSE). Use it, change it and share it freely, as long as you keep the licence text. Samsung and Galaxy are trademarks of Samsung Electronics, used here only to say what the app works with.
