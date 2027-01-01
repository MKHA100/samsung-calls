# How the phone and the Mac find and talk to each other

Two programs work together:

- **The helper** runs on the phone. It can see calls and reach the call's sound.
- **The app** runs on the Mac. It shows calls and uses the Mac's microphone and speakers.

They have to solve two problems without wasting battery or asking the same question over and over:

| Problem | Solution |
|---|---|
| Where is the phone on the network right now? | **Bonjour**: the phone announces itself, and the Mac listens |
| Did something just happen, such as a call? | **Doorbell**: Android notifies the helper, which tells the Mac |

Bonjour gets them connected. The doorbell decides when there is something to say.

```mermaid
flowchart LR
    subgraph Phone
        A[Android] -- "doorbell: call or Wi-Fi changed" --> H[Helper]
    end
    subgraph Mac
        W[Bonjour listener] -- "try connecting" --> M[App]
    end
    H -. "Bonjour: I am here" .-> W
    M <== "private link: TLS 1.3<br/>calls, commands, sound" ==> H
```

## Before the first connection: pairing

This happens over `adb`, normally with the USB cable, each time the helper is started.

1. The Mac makes two new certificates, one for itself and one for the phone.
2. It picks a random port and a random name, such as `calls-3f9a12bc`.
3. It gives the phone its certificate and key, the Mac's certificate, the port and the name.
4. The phone reads that file into memory and deletes it.

Now each side knows exactly which certificate to expect from the other.

## Bonjour: finding the phone

Bonjour is how printers and speakers appear on a network by themselves. A device announces "I offer this service, under this name, on this port" to the local network, and any device can listen. No server or internet is involved.

The phone needs this because the router can give it a different address each time it joins.

| | Phone | Mac |
|---|---|---|
| **Role** | Announces | Listens |
| **Uses** | Android's `NsdManager` | Apple's `NWBrowser` |
| **Service type** | `_mac-calls._tcp` | `_mac-calls._tcp` |
| **When** | While it is on the chosen Wi-Fi network | All the time the app is open |
| **Code** | `PrivateLink.java`, `announce()` | `Watcher.swift` |

An announcement is only a **hint**. Anyone on the network could copy the name, so the Mac tries up to three matches and the certificates decide which one is real. The announced name is random and says nothing about the owner.

## The doorbell: knowing when something happens

There are two ways to know someone is at your door: look outside every few seconds, or fit a doorbell. The first version of the helper kept looking. Now it registers with Android once and waits.

| Doorbell | Android feature | What the helper does |
|---|---|---|
| **Call** | `TelephonyCallback`, one for each SIM | Checks the call state and tells the Mac |
| **Wi-Fi** | `NetworkCallback` | Opens, moves or closes the private link, and announces it again |

The helper uses almost no processor time while it waits. During a call it also checks twice a second, because the sound can start or stop slightly after the call does.

## Joining the two: the phone comes home

The Wi-Fi doorbell on the phone leads to a Bonjour announcement, which is what wakes the Mac.

```mermaid
sequenceDiagram
    participant A as Android
    participant H as Helper (phone)
    participant M as App (Mac)
    A->>H: Doorbell: Wi-Fi connected, new address
    H->>H: Is this the chosen network?
    H->>H: Listen on that address
    H-->>M: Bonjour: calls-3f9a12bc is here
    M->>H: Connect
    H->>M: Phone's certificate
    M->>H: Mac's certificate
    Note over H,M: Each accepts only the exact certificate from pairing
    H->>M: HELLO and helper version
    M->>H: Ping every 5 seconds
    H->>M: Pong
```

If it is a different network, the helper does not listen or announce at all.

## A call arrives

They are already connected, so Bonjour is not involved.

```mermaid
sequenceDiagram
    participant A as Android
    participant H as Helper (phone)
    participant M as App (Mac)
    A->>H: Doorbell: call state changed
    H->>M: RINGING and the number
    H->>M: NAME and the contact's name
    Note over M: Popup and ringtone
    M->>H: answer
    A->>H: Doorbell: call active
    H->>M: CALL ACTIVE
    M->>H: bridge
    loop Every 20 ms
        H->>M: Caller's voice
        M->>H: Your voice
    end
    A->>H: Doorbell: call ended
    H->>M: IDLE
```

The helper does not touch the call's sound until the Mac sends `bridge`. A call you answer on the phone stays on the phone.

## Who starts first does not matter

| Situation | What gets them connected |
|---|---|
| Phone is home, then the app opens | The app first tries the phone's last address, then hears its announcement |
| App is open, then the phone comes home | The phone's Wi-Fi doorbell, then its announcement |
| Mac joins Wi-Fi or wakes up | The Mac tries again at once |
| Router gives the phone a new address | The phone announces the new one |
| An announcement is missed | The Mac checks after 5, 15 and 30 seconds, then every 60 |
| Announcing fails on the phone | The phone tries again after 30 seconds |
| Wi-Fi disappears without warning | Either side gives up after about 20 seconds of silence |
| The phone restarts | The helper is gone. Connect the USB cable once to start it again |

The repeated checks are a safety net. Sleeping phones and some routers can drop announcements.

## What travels on the private link

Every message has the same shape: one letter for the type, four bytes for the length, then the content.

| Type | Direction | Content |
|---|---|---|
| `A` | Both | Sound: 16 kHz, mono, 16-bit |
| `S` | Phone → Mac | Status, such as `RINGING`, `CALL ACTIVE`, `IDLE`, contacts and recents |
| `C` | Mac → phone | Commands, such as `answer`, `hangup`, `mute`, `dial` |

Late sound is worse than missing sound in a conversation, so both sides drop audio instead of letting a delay build up.

## Where to look in the code

| File in `app/` | Job |
|---|---|
| `CallServer.java` | The helper: both doorbells, call control and call sound |
| `PrivateLink.java` | The phone's side of the private link, and its announcement |
| `Watcher.swift` | Listens for announcements |
| `CallModel.swift` | Decides when to connect, and tracks the call |
| `Phone.swift` | Connects, and starts or updates the helper |
| `Link.swift` | The Mac's side of the private link |
| `Pairing.swift` | Makes the certificates |
