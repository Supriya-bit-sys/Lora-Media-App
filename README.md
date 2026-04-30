# LoRa Media App

A Flutter mobile app for sending LoRa-based text, image, and audio media through BLE-connected LoRa gateway devices.

The Flutter app talks to a nearby BLE gateway. The gateway handles the LoRa side, packet forwarding, discovery, and encrypted peer communication described in [PROTOCOL.md](PROTOCOL.md).

## Requirements

- Flutter SDK installed and added to `PATH`
- Android Studio or VS Code with Flutter/Dart plugins
- Android SDK and a connected Android phone or emulator
- Arduino IDE or PlatformIO for uploading the LoRa gateway sketches
- LoRa/BLE hardware supported by the sketches in `lib/`

This app uses Bluetooth, location, camera, microphone, media, and notification permissions. For the best result, test on a real Android phone because BLE and hardware media permissions may not behave fully in an emulator.

## Clone And Install

```bash
git clone <your-repository-url>
cd lora_media_app
flutter pub get
```

Check that Flutter can see your device:

```bash
flutter doctor
flutter devices
```

## Run The Flutter App

Connect your Android phone with USB debugging enabled, then run:

```bash
flutter run
```

To build an APK:

```bash
flutter build apk
```

The APK will be created under:

```text
build/app/outputs/flutter-apk/
```

## Upload The LoRa Sketches

The LoRa gateway/server sketches are stored in the `lib/` folder:

- `lib/server.ino` - LoRa server node
- `lib/heltec1.ino` - Heltec1/client gateway node, node ID `1`
- `lib/heltec2.ino` - Heltec2/client gateway node, node ID `2`

Open the required `.ino` file in Arduino IDE or PlatformIO, select your board and port, install the board libraries needed for your LoRa hardware, then upload the sketch.

After uploading:

1. Power the LoRa server node.
2. Power the Heltec1 and Heltec2 gateway nodes.
3. Open the Flutter app on the phone.
4. Allow Bluetooth, location, camera, microphone, media, and notification permissions when Android asks.
5. Scan for the BLE gateway from the app and connect.
6. Use the app to discover peers and send text, image, or audio messages.

## Common Commands

```bash
flutter pub get
flutter analyze
flutter test
flutter clean
flutter run
```

If the app does not find the gateway, make sure Bluetooth and location are enabled on the phone, the gateway sketch is running, and the phone is close to the BLE gateway.

## Project Files

- `lib/main.dart` - main Flutter UI and BLE/media logic
- `lib/database_service.dart` - local app database helper
- `lib/server.ino` - LoRa server sketch
- `lib/heltec1.ino` - Heltec1 gateway sketch
- `lib/heltec2.ino` - Heltec2 gateway sketch
