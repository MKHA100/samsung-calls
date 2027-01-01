# How it was built

The goal was simple to say: when the phone rings, answer on the Mac and talk through the Mac, as an iPhone user can. This is how it got there, including what did not work.

The project was built with Claude Code, an AI coding assistant, over many rounds of trying it on a real phone.

## 1. Bluetooth: control, but no sound

A car kit does exactly this job over Bluetooth, using the Hands-Free Profile (HFP). So the first idea was to make the Mac act like a car kit.

HFP has two parts:

- **Control**: short text commands such as "answer" and "hang up".
- **Sound**: a separate channel called SCO.

Control worked. The program in `bluetooth/` saw incoming calls and answered them. But the sound stayed on the phone.

The cause was on the Mac. Calling `connectSCO` in Apple's IOBluetooth framework always returned `0xE00002C7`, which means "unsupported", before anything reached the phone. Changing codecs or settings could not fix that. Bluetooth earphones work with a Mac because there the Mac plays the *phone* role, not the car kit role.

**Lesson:** test the riskiest part first. Here that was the sound, not the answer button.

## 2. Finding another way to the sound

Ordinary Android apps cannot touch call audio. But the user that `adb shell` runs as has extra permissions, including `CALL_AUDIO_INTERCEPTION`, `CAPTURE_AUDIO_OUTPUT` and `MODIFY_PHONE_STATE`.

Android can run a Java program as that user without installing an app, using `app_process`. A tiny read-only check (`wifi/Probe.java`) asked the phone whether its call audio could be intercepted. It said yes, so the plan was possible without root.

## 3. First working call

`wifi/` is a Terminal program with a helper on the phone.

| Direction | How |
|---|---|
| Caller → Mac | `getCallDownlinkExtractionAudioRecord` gives the caller's voice |
| Mac → caller | An `AudioTrack` aimed at the phone line (`TYPE_TELEPHONY`) |

Sound is 16 kHz, mono, 16-bit, in pieces of 20 ms. Each message is one letter for its type (`A` audio, `S` status, `C` command), four bytes for the length, then the data.

Two problems showed up in the first calls:

- **No sound on the Mac.** The audio engine failed with error -10875. With echo cancelling on, the mixer and output need an explicit mono format.
- **Ringing was not noticed.** The phone's audio mode did not change when it rang. Asking Android's Telecom service for the call state worked.

After that, both sides could hear each other.

## 4. A real app

The Terminal program became a Mac app: a popup for incoming calls, then a window with Recents, Contacts and a Keypad. A call fills the window if you are using it, and is a popup otherwise, never both.

## 5. A doorbell instead of constant checking

The first helper asked "is there a call?" several times a second. Now Android tells it, through a `TelephonyCallback` for calls and a `NetworkCallback` for Wi-Fi. The helper sleeps until something happens, and only rechecks quickly during a call.

## 6. The private link

At first everything went through Android's Wireless debugging. It turned off whenever Wi-Fi dropped, and it is a powerful feature to leave on.

So the helper got its own connection:

1. The Mac makes two new certificates, one for itself and one for the phone.
2. The phone's is handed over through the already trusted `adb` connection.
3. From then on they connect directly with TLS 1.3, and each side accepts only the other's certificate.

The helper is detached from `adb`, so it carries on when Wireless debugging is off. It listens only on the chosen Wi-Fi network.

Connections with no certificate, the wrong certificate, a fake with the same name, older TLS, random bytes and plain text were all refused. Sixty connections at once did not stop it. Silent or very slow connections are cut off.

## 7. Finding each other again

The phone's address can change, so the helper announces itself with Bonjour, the system printers use to appear on a network. The Mac listens all the time and tries every match. The certificate decides which one is real, so a fake announcement cannot take over.

The Mac also tries again when it joins Wi-Fi or wakes up. As a safety net it checks after 5, 15, 30 and then every 60 seconds.

In a test with a fake phone announcing itself at the same time, the Mac reconnected about one second after the real phone came back.

## What is still open

- Only tested on one phone model.
- The helper must be started again after the phone restarts. A small Android companion app could help with this.
- If USB debugging and Wireless debugging are both off, the helper probably stops. This is the likely cause of one disconnection, not a proven one.
- Not fully tested: long periods asleep, battery use over days, and the Mac sleeping and waking.
