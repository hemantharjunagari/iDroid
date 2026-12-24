# iDroid

Lightweight, battery-efficient **Android 16 (API 36) ↔ macOS** Continuity companion suite built with 100% native **Kotlin** and **Swift/SwiftUI** — no Electron, Node, Python, or cloud servers.

## Structure

- [protocol/SPEC.md](protocol/SPEC.md) — iDroid v1 wire protocol spec (`_idroid._tcp.`, TLS 1.3 + ECDSA P-256 pinning, 6-digit SAS pairing, binary framing for files & H.264 video).
- [protocol/test-vectors.json](protocol/test-vectors.json) — shared byte-for-byte test vectors verified by both Swift and Kotlin test suites.
- `mac/` — native Swift/SwiftUI menu bar companion app (`IDroidProtocol`, `IDroidMac`, `IDroidProtocolTests`, `scripts/bundle-app.sh`).
- `android/` — native Kotlin/Jetpack Compose Android 16 (`compileSdk 36`, `targetSdk 36`) project scaffold with hardware-backed `AndroidKeyStore` TLS identity, `NsdManager` discovery, `connectedDevice` foreground service, and Share Sheet integration.

## Mac Companion App

Run protocol vector tests:
```bash
cd mac && swift test
```

Build and bundle `iDroid.app` (menu bar app, release build):
```bash
cd mac && ./scripts/bundle-app.sh
open mac/build/iDroid.app
```

## Android 16 App

Requires JDK 17+ and Android SDK (API 36) command-line tools (`ANDROID_HOME` set, plus `adb` for installing to a device).

Once installed:
```bash
cd android
gradle testDebugUnitTest   # or ./gradlew after generating wrapper
gradle assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

> **Note:** On this machine, Swift 6.4.4 CLI tools are installed so the Mac app builds and tests immediately. Java JDK and Android SDK/adb are not yet installed.
