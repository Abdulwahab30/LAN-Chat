# LAN Chat

Two Flutter apps that chat and swap files over a plain WebSocket on a local
link — no internet, no accounts, no server infrastructure. Built for a
Windows PC talking to an Android phone over USB tethering, but any LAN/Wi-Fi
link between the two works the same way.

- **`lan_chat_pc`** — Windows desktop client. Connects out to the phone's IP.
- **`lan_chat_phone`** — Android app. Runs the WebSocket server and stays
  alive in the background via a foreground service.

## Architecture

```mermaid
flowchart LR
    subgraph PC["lan_chat_pc (Windows)"]
        A[WebSocket client]
    end
    subgraph Phone["lan_chat_phone (Android)"]
        B[HttpServer + WebSocket server]
        C[Foreground service<br/>keeps the isolate alive]
    end
    A <-->|"ws://&lt;phone-ip&gt;:8787"| B
    C -.keeps running.-> B
```

The phone is always the server (`HttpServer.bind(anyIPv4, 8787)`); the PC is
always the client. The PC finds the phone by itself: it pings UDP port `8788`
on every adapter's subnet and on the default gateway (which is the phone when
tethering), and the phone answers. You can still type an IP under Settings (⚙).

## Features

- **Auto-connect** — the PC searches for the phone on startup and after every
  drop, so a changed IP is picked up without typing anything.
- **Text chat** over a single persistent WebSocket connection.
- **File and folder transfer over HTTP** — sending only announces the file or
  folder; the receiver's tap moves the bytes, streamed disk to disk and resumed
  where they left off if the link drops. Received items land in
  `Downloads\LanChat` (PC) or `Download/LanChat` (phone).
- **Auto-reconnect** — dead links are noticed by WebSocket pings and the PC
  reconnects (1s → 2s → 4s → 8s) until you disconnect manually.
- **Background survival** (phone side) — an Android foreground service keeps
  the WebSocket alive when the screen locks or the app is backgrounded.
- **Message timestamps**, animated message entrance, and connection-state
  transitions (status dot, status text, button enable/disable) are all
  animated rather than snapping.
- Dark, frosted-glass UI shared by both apps (`Glass`/`GlassBackground`
  widgets — blurred, tinted panels over a soft gradient background).

## Wire protocol

Chat and control frames travel over one WebSocket. File bytes use separate
HTTP requests on the same port, so a large transfer never blocks the chat. The
code is in `lan_chat_shared/lib/transfer.dart`.

| What | Direction | Purpose |
|---|---|---|
| plain text frame | either | chat message |
| `{"type":"offer","id","name","dir","files":[[path,size]]}` | offering side → other | announce a file or folder |
| `GET /dl/{id}/{index}` with `Range` | PC → phone | PC downloads a file |
| `{"type":"get","id","index","offset"}` | phone → PC | phone asks for a file |
| `POST /ul/{id}/{index}` | PC → phone | PC sends what was asked for |

### Discovery (separate from the chat socket)

A tiny UDP exchange on port `8788`, unrelated to the WebSocket on `8787`,
just to find the phone's IP:

```mermaid
sequenceDiagram
    participant PC
    participant Phone

    PC->>Phone: UDP "LAN_CHAT_DISCOVER" (subnet broadcasts and gateway, :8788)
    Phone-->>PC: UDP "LAN_CHAT_HERE" (from the phone's real IP)
    Note over PC: Fills in the host field and connects
```

If nothing answers, the PC tries the last address and keeps searching.

## Setup

### Prerequisites
- [Flutter SDK](https://docs.flutter.dev/get-started/install) (Dart SDK `^3.13.1`, per `pubspec.yaml`)
- Windows desktop support enabled (`flutter config --enable-windows-desktop`) for `lan_chat_pc`
- Android toolchain (Android Studio + SDK) for `lan_chat_phone`
- Both devices on the same network — either USB tethering (phone → PC) or the same Wi-Fi

### 1. Get dependencies
```sh
cd lan_chat_pc && flutter pub get
cd ../lan_chat_phone && flutter pub get
```

### 2. Run the phone app first
It's the server — start it, grant the notification and battery-optimization
prompts (needed for the foreground service to keep the socket alive), and
note the phone's IP address.
```sh
cd lan_chat_phone
flutter run   # or: flutter build apk --release
```

### 3. Run the PC app
```sh
cd lan_chat_pc
flutter run -d windows   # or: flutter build windows --release
```

### 4. Connect
Just open both apps. The PC finds the phone and the status dot turns green.
The first time you send a folder from the phone, Android asks you to allow
"All files access".

## Building release binaries

Always build with `--no-tree-shake-icons`. Flutter's default icon tree-shaking
subsets the icon font down to only the glyphs it detects as statically used —
and its "up to date" cache has been observed to skip regenerating that subset
even after a new icon is added in source, silently shipping a build with a
missing glyph (renders as nothing). Neither app is size-sensitive enough for
the savings to matter, so this is disabled outright rather than chased per
icon.

```sh
# Windows .exe
cd lan_chat_pc && flutter build windows --release --no-tree-shake-icons
# → lan_chat_pc/build/windows/x64/runner/Release/lan_chat_pc.exe

# Android .apk
cd lan_chat_phone && flutter build apk --release --no-tree-shake-icons
# → lan_chat_phone/build/app/outputs/flutter-apk/app-release.apk
```

## Known limits

- **No access control on the server** — the phone accepts any WebSocket
  connection on port `8787`, and answers any discovery ping on `8788`. Fine
  over a private USB-tethered link; on shared Wi-Fi, anything else on that
  network could find and connect to it too.
- **Empty sub-folders** are not copied when sending a folder.
- **Phone-picked single files** are first copied to the app's cache by the
  Android file picker, so very large ones take a moment and need free space.
- Two-device design: the phone server only tracks one active socket at a
  time, so a second client connecting will replace the first.
