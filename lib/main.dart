import 'dart:convert';
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter/services.dart';
import 'database_service.dart';
import 'dart:io';
import 'package:geolocator/geolocator.dart';
import 'package:image_picker/image_picker.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:flutter_avif/flutter_avif.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:record/record.dart';
import 'package:audioplayers/audioplayers.dart';
enum MediaMode {
  idle,
  recording,
  ptt,
  image,
}


void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Enhanced logging to help debug radio timing
  FlutterBluePlus.setLogLevel(LogLevel.info);
  NotificationService.instance.init();
  runApp(const MyApp());
}

class NotificationService {
  NotificationService._();
  static final NotificationService instance = NotificationService._();

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  Future<void> init() async {
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const settings = InitializationSettings(android: androidInit);
    await _plugin.initialize(settings);

    const androidChannel = AndroidNotificationChannel(
      'messages',
      'Messages',
      description: 'Incoming messages',
      importance: Importance.high,
    );
    await _plugin
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(androidChannel);
  }

  Future<void> showMessage({
    required String title,
    required String body,
  }) async {
    const androidDetails = AndroidNotificationDetails(
      'messages',
      'Messages',
      channelDescription: 'Incoming messages',
      importance: Importance.high,
      priority: Priority.high,
    );
    const details = NotificationDetails(android: androidDetails);
    await _plugin.show(
      DateTime.now().millisecondsSinceEpoch.remainder(100000),
      title,
      body,
      details,
    );
  }
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
        useMaterial3: true,
      ),
      home: const ScanScreen(),
    );
  }
}

// --- SCAN SCREEN ---
class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key});
  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen> {
  bool _isScanning = false;
  late StreamSubscription<bool> _scanSubscription;

  @override
  void initState() {
    super.initState();
    _requestPermissions();
    _scanSubscription = FlutterBluePlus.isScanning.listen((s) {
      if (mounted) setState(() => _isScanning = s);
    });
  }

  @override
  void dispose() {
    _scanSubscription.cancel();
    super.dispose();
  }

  Future<void> _requestPermissions() async {
    await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.location,
      Permission.locationWhenInUse,
      Permission.camera,
      Permission.microphone,
      Permission.notification,
    ].request();
  }

  void _startScan() async {
    try {
      final btState = await FlutterBluePlus.adapterState.first;
      if (btState != BluetoothAdapterState.on) {
        await _promptEnableBluetooth();
        return;
      }

      final locationEnabled = await Geolocator.isLocationServiceEnabled();
      if (!locationEnabled) {
        await _promptEnableLocation();
        return;
      }

      await FlutterBluePlus.startScan(
        timeout: const Duration(seconds: 15),
        withKeywords: ["Heltec"], // Filter specifically for your boards
      );
    } catch (e) {
      debugPrint("Scan Error: $e");
    }
  }

  Future<void> _promptEnableBluetooth() async {
    if (!mounted) return;
    await showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text("Bluetooth is off"),
        content:
            const Text("Please enable Bluetooth to scan for nearby devices."),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text("Cancel"),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(context);
              try {
                await FlutterBluePlus.turnOn();
              } catch (_) {
                // If user rejects or device can't turn on programmatically.
              }
            },
            child: const Text("Turn on"),
          ),
        ],
      ),
    );
  }

  Future<void> _promptEnableLocation() async {
    if (!mounted) return;
    await showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text("Location is off"),
        content: const Text(
            "Please enable Location services to scan for nearby devices."),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text("Cancel"),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(context);
              await Geolocator.openLocationSettings();
            },
            child: const Text("Open settings"),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("LoRa-BLE Gateway")),
      body: Column(
        children: [
          LinearProgressIndicator(value: _isScanning ? null : 0),
          Expanded(
            child: StreamBuilder<List<ScanResult>>(
              stream: FlutterBluePlus.scanResults,
              builder: (context, snapshot) {
                final results = snapshot.data ?? [];
                return ListView.builder(
                  itemCount: results.length,
                  itemBuilder: (context, index) {
                    final r = results[index];
                    return ListTile(
                      leading: const Icon(Icons.router),
                      title: Text(r.device.platformName.isEmpty ? "Unknown" : r.device.platformName),
                      subtitle: Text(r.device.remoteId.str),
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => ChatScreen(device: r.device)),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _isScanning ? null : _startScan,
        label: Text(_isScanning ? "Scanning..." : "Search Devices"),
        icon: const Icon(Icons.bluetooth_searching),
      ),
    );
  }
}

// --- CHAT SCREEN ---
class ChatScreen extends StatefulWidget {
  final BluetoothDevice device;
  const ChatScreen({required this.device, super.key});

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  bool _chunkInFlight = false;
  final Set<String> _earlyChunkAcks = {};
 Future<void> _transportCooldown() async {
  _log("transport cooldown");

  // allow BLE + LoRa buffers to flush
  await Future.delayed(
      const Duration(milliseconds: 60));
}
Uint8List _silentPcmFrame() {
  // 20ms @ 8kHz mono 16bit
  // 8000 samples/sec → 160 samples / 20ms
  // 160 samples × 2 bytes
  return Uint8List(320);
}

MediaMode _mediaMode = MediaMode.idle;
bool _canStart(MediaMode mode) {
  return _mediaMode == MediaMode.idle ||
         _mediaMode == mode;
}
  // ===============================
  // WhatsApp-like image compression
  // ===============================
  static const int _maxDimension = 960;
  static const int _targetSizeKb =15;
  static const int _minQuality = 35;
  static const int _maxQuality = 75;
  static const int _minQuantizer = 0;
  static const int _maxQuantizer = 63;
  static const String _nativeImageFormat = "WEBP";
  static const String _logTag = "LORA_CHAT";

  static const int _maxAllowedPackets = 120;
  static const int _loraPayloadBytes = 150; // your effective chunk size
  
  void _log(String message) {
    debugPrint("[$_logTag] $message");
  }
  int _estimatePacketCount(int byteLength) {
  final b64Length = ((byteLength + 2) ~/ 3) * 4;
  return (b64Length / _loraPayloadBytes).ceil();
}
List<String> _getAllChatImages() {
  final images = <String>[];

  for (final msg in chatMessages) {
    if (msg is GestureDetector &&
        msg.child is MessageBubble) {

      final bubble =
          msg.child as MessageBubble;

      if (bubble.isImage) {
        images.add(bubble.content);
      }
    }
  }

  return images;
}
  void _clearPttBuffers(String reason) {
    _incomingBuffer = "";
    _log("ptt buffers cleared reason=$reason");
  }
  Future<void> _resetMedia() async {

  _log("RESET MEDIA");

  try {

    // stop realtime PTT stream
    await _realtimePttSubscription?.cancel();
    _realtimePttSubscription = null;

    // stop recorder if running
    if (await _audioRecorder.isRecording()) {
      await _audioRecorder.stop();
    }

    // stop codec playback
    await _codec2Channel.invokeMethod(
        "stopRealtimePlayback");

  } catch (_) {}

  _recordStopTimer?.cancel();

  _isRecordingAudio = false;
  _isRealtimeTalking = false;

  _incomingBuffer = "";

  _mediaMode = MediaMode.idle;
}
  img.Image _resizeImage(img.Image source) {
    final w = source.width;
    final h = source.height;
    if (w <= _maxDimension && h <= _maxDimension) return source;

    int newW;
    int newH;
    if (w > h) {
      newW = _maxDimension;
      newH = (h * _maxDimension / w).round();
    } else {
      newH = _maxDimension;
      newW = (w * _maxDimension / h).round();
    }
    return img.copyResize(source, width: newW, height: newH);
  }

  img.Image _denoiseImage(img.Image source) {
    // Lightweight denoise approximation (OpenCV NLM alternative).
    return img.gaussianBlur(source, radius: 1);
  }

  int _qualityToQuantizer(int quality) {
    final q = ((100 - quality) * 0.63).round();
    if (q < _minQuantizer) return _minQuantizer;
    if (q > _maxQuantizer) return _maxQuantizer;
    return q;
  }
  Future<void> _dispatchFrame(String line) async {

  try {

    if (line.startsWith("I|")) {
      await _handleImagePipePacket(
          line.substring(2));
      return;
    }

    if (line.startsWith("A|")) {
      await _handleAudioPipe(
          line.substring(2));
      return;
    }

    if (line.startsWith("R|")) {
      await _handleRealtimePipe(
          line.substring(2));
      return;
    }

    if (line.startsWith("T|")) {
      await _handleTextPipe(
          line.substring(2));
      return;
    }

    _log("unknown frame dropped SAFE: $line");

  } catch (e) {
    _log("dispatch error: $e");
  }
}
  Future<void> _handleTextPipe(String line) async {

  final parts = line.split("|");
  if (parts.isEmpty) return;

  final type = parts[0];

  /// =========================
  /// TEXT MESSAGE RECEIVED
  /// =========================
  if (type == "MSG") {

    if (parts.length < 4) return;

    final id = parts[1];
    final ts = int.parse(parts[2]);
    final text = parts.sublist(3).join("|");

    final exists =
        await DatabaseService.messageExists(id);

    if (!exists) {
      await DatabaseService.insertMessage({
        "id": id,
        "text": text,
        "timestamp": ts,
        "status": "delivered",
        "fromUser": "REMOTE"
      });
    }

    /// ✅ delivery ACK
    await _writeRawLine("T|ACK|$id");

    _loadMessagesFromDB();
  }

  /// =========================
  /// DELIVERY ACK RECEIVED
  /// =========================
  else if (type == "ACK") {

    final id = parts[1];

    await DatabaseService.updateStatus(
        id,
        "delivered");

    _loadMessagesFromDB();
  }

  /// =========================
  /// CHUNK ACK (SAFE IGNORE)
  /// =========================
  else if (type == "CACK") {

    _log("text pipe ignoring CACK");
  }

  /// =========================
  /// DONE ACK (SAFE CLEANUP)
  /// =========================
  else if (type == "DACK") {

    final id = parts[1];

    _doneAckWaiters.remove(id);

    _log("text dack cleanup id=$id");
  }

  /// =========================
  /// CHUNK NACK (IGNORE)
  /// =========================
  else if (type == "CNAK") {

    _log("text pipe ignoring CNAK");
  }
}
Future<void> _handleRealtimePipe(
    String line) async {

  final parts = line.split("|");
  final type = parts[0];

  if (type == "RT_START") {
    await _codec2Channel
        .invokeMethod("startRealtimePlayback");
  }

  else if (type == "RT_AUDIO" &&
           parts.length >= 2) {

    final codec2 =
        base64Decode(parts[1]);

    final pcm =
        await _codec2Decode(
            Uint8List.fromList(codec2));

    if (pcm.isNotEmpty) {
      await _codec2Channel.invokeMethod(
        "playPcm",
        {"pcm": pcm},
      );
    }
  }

  else if (type == "RT_STOP") {
    await _codec2Channel
        .invokeMethod("stopRealtimePlayback");
  }
  else if (
      type == "ACK" ||
      type == "CACK" ||
      type == "DACK" ||
      type == "CNAK") {

    _log("RT control ignored");
  }
}
Future<void> _handleAudioPipe(String line) async {

  final parts = line.split("|");
  if (parts.isEmpty) return;

  final type = parts[0];

  /// =========================
  /// AUDIO CHUNK RECEIVED
  /// =========================
  if (type == "CHUNK") {

    final id = parts[1];
    final seq = int.parse(parts[2]);
    final total = int.parse(parts[3]);
    final payload = parts[4];

    final decoded = base64Decode(payload);

    audioBuffer.putIfAbsent(
        id,
        () => List.generate(total, (_) => []));

    if (audioBuffer[id]![seq].isEmpty) {
      audioBuffer[id]![seq] = decoded;
    }

    /// ✅ send chunk ACK
    await _writeRawLine("A|CACK|$id|$seq");
  }

  /// =========================
  /// AUDIO COMPLETE
  /// =========================
  else if (type == "DONE") {
    
    final id = parts[1];
    if (!audioBuffer.containsKey(id)) return;
    if (audioBuffer[id]!.any((c) => c.isEmpty)) {
  _log("audio done but chunks missing");
  return;
}
  

    final full = <int>[];
    for (final p in audioBuffer[id]!) {
      full.addAll(p);
    }

    final pcm =
        await _codec2Decode(Uint8List.fromList(full));

    final wav = _buildWavFromPcm(pcm);

    final dir =
        await getApplicationDocumentsDirectory();

    final file =
        File("${dir.path}/$id.wav");

    await file.writeAsBytes(wav);

    /// ✅ done ACK
    await _writeRawLine("A|DACK|$id");

    audioBuffer.remove(id);
    _loadMessagesFromDB();
  }

  /// =========================
  /// CHUNK ACK RECEIVED
  /// =========================
  else if (type == "CACK") {

    final id = parts[1];
    final seq = int.parse(parts[2]);

    final key = "$id:$seq";

    final waiter = _chunkAckWaiters[key];

    if (waiter != null &&
        !waiter.isCompleted) {

      waiter.complete();
      _log("cack matched id=$id seq=$seq");

    } else {

      /// ⭐ EARLY ACK STORAGE
      _earlyChunkAcks.add(key);
      _log("early cack stored id=$id seq=$seq");
    }
  }

  /// =========================
  /// DONE ACK RECEIVED
  /// =========================
  else if (type == "DACK") {

    final id = parts[1];

    final waiter = _doneAckWaiters[id];

    if (waiter != null &&
        !waiter.isCompleted) {

      waiter.complete();
      _log("dack matched id=$id");
    }

    /// cleanup sender cache
    _mediaCache.remove(id);
    _mediaChunkSize.remove(id);
    _mediaTotalChunks.remove(id);
    _mediaChunkType.remove(id);
  }

  /// =========================
  /// MISSING CHUNK REQUEST
  /// =========================
  else if (type == "CNAK") {

    final id = parts[1];
    final seq = int.parse(parts[2]);

    final bytes = _mediaCache[id];
    final chunkSize = _mediaChunkSize[id];
    final total = _mediaTotalChunks[id];

    if (bytes == null ||
        chunkSize == null ||
        total == null) return;

    final start = seq * chunkSize;
    int end = start + chunkSize;
    if (end > bytes.length) end = bytes.length;

    final chunk = bytes.sublist(start, end);

    await _writeRawLine(
      "A|CHUNK|$id|$seq|$total|${base64Encode(chunk)}"
    );

    _log("cnak resend id=$id seq=$seq");
  }

  /// =========================
  /// SIMPLE DELIVERY ACK
  /// =========================
  else if (type == "ACK") {

    final id = parts[1];

    await DatabaseService.updateStatus(
        id, "delivered");

    _loadMessagesFromDB();
  }
}
  Future<img.Image?> _decodeAnyToImage(Uint8List bytes) async {
    final decoded = img.decodeImage(bytes);
    if (decoded != null) return decoded;

    try {
      final frames = await decodeAvif(bytes);
      if (frames.isEmpty) return null;
      final ui.Image uiImage = frames.first.image;
      final byteData =
          await uiImage.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (byteData == null) return null;

      return img.Image.fromBytes(
        width: uiImage.width,
        height: uiImage.height,
        bytes: byteData.buffer,
        numChannels: 4,
        order: img.ChannelOrder.rgba,
      );
    } catch (_) {
      return null;
    }
  }

  Future<Uint8List> _encodeAvifWithQuality(
    Uint8List inputBytes,
    int quality,
  ) async {
    final q = _qualityToQuantizer(quality);
    return encodeAvif(
      inputBytes,
      speed: 10,
      maxThreads: 4,
      minQuantizer: q,
      maxQuantizer: q,
      minQuantizerAlpha: q,
      maxQuantizerAlpha: q,
      keepExif: false,
    );
  }

  Future<Uint8List> _compressToTargetAvif(img.Image source) async {
    int low = _minQuality;
    int high = _maxQuality;

    final inputBytes = Uint8List.fromList(img.encodePng(source));
    Uint8List bestBytes = await _encodeAvifWithQuality(inputBytes, _minQuality);
    while (low <= high) {
      final mid = (low + high) ~/ 2;
      final bytes = await _encodeAvifWithQuality(inputBytes, mid);
      final sizeKb = bytes.length / 1024.0;

      if (sizeKb <= _targetSizeKb) {
        bestBytes = bytes;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return bestBytes;
  }

  Future<Uint8List> _whatsappStyleOptimizeBytes(Uint8List bytes) async {
    final decoded = await _decodeAnyToImage(bytes);
    if (decoded == null) return Uint8List(0);

    final resized = _resizeImage(decoded);
    final denoised = _denoiseImage(resized);
    return _compressToTargetAvif(denoised);
  }

  Future<Uint8List> _whatsappStyleOptimize(File file) async {
    return _whatsappStyleOptimizeBytes(await file.readAsBytes());
  }

  BluetoothCharacteristic? targetChar;
  static const MethodChannel _codec2Channel =
      MethodChannel("com.example.lora_voice_app/codec2");

  final TextEditingController controller = TextEditingController();
  final List<Widget> chatMessages = [];
  final ScrollController _scrollController = ScrollController();
  Map<String, List<List<int>>> audioBuffer = {};
  Map<String, int> audioTotal = {};
  final Map<String, List<String>> _imageBuffer = {};
  final Map<String, int> _imageTotal = {};
  String? _activeIncomingImageId;
  final Map<String, List<String>> _txImageChunks = {};
  final Map<String, int> _audioLastSeenMs = {};
  final Map<String, int> _imageLastSeenMs = {};
  final Map<String, Map<int, int>> _cnakRetryCount = {};
  final Map<String, Map<int, int>> _cnakLastMs = {};
  final Map<String, Completer<void>> _chunkAckWaiters = {};
  final Map<String, Completer<void>> _doneAckWaiters = {};
  final Map<String, List<int>> _mediaCache = {};
  final Map<String, int> _mediaChunkSize = {};
  final Map<String, int> _mediaTotalChunks = {};
  final Map<String, String> _mediaChunkType = {};
 
  final AudioRecorder _audioRecorder = AudioRecorder();
  final AudioPlayer _audioPlayer = AudioPlayer();
  String? _recordingPath;
  bool _isRecordingAudio = false;
  bool _isRealtimeTalking = false;
  String _incomingBuffer = "";
  bool _isSendingMedia = false;
  bool isReady = false;
  Timer? _retryTimer;
  Timer? _imageCleanupTimer;
  Timer? _recordStopTimer;
  StreamSubscription<Uint8List>? _realtimePttSubscription;
  Future<void> _writeQueue = Future.value();

  StreamSubscription? _notifySubscription;
  StreamSubscription? _connectionSubscription;

  @override
  void initState() {
    super.initState();
    _log("initState device=${widget.device.remoteId.str}");
    _initConnection();
    _loadMessagesFromDB();
    _startRetryEngine();
    _startImageCleanupEngine();
  }

  @override
  void dispose() {
    _log("dispose device=${widget.device.remoteId.str}");
    _notifySubscription?.cancel();
    _connectionSubscription?.cancel();
    _retryTimer?.cancel();
    _imageCleanupTimer?.cancel();
    _recordStopTimer?.cancel();
    _realtimePttSubscription?.cancel();
    _audioRecorder.dispose();
    _audioPlayer.dispose();
    _codec2Channel.invokeMethod("stopRealtimePlayback");
    _scrollController.dispose();
    widget.device.disconnect();
    super.dispose();
  }
  Future<void> pickImage() async {
    _log("pickImage open source picker");
    final picker = ImagePicker();
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      builder: (context) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.camera_alt),
              title: const Text("Camera"),
              onTap: () => Navigator.pop(context, ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo),
              title: const Text("Gallery"),
              onTap: () => Navigator.pop(context, ImageSource.gallery),
            ),
          ],
        ),
      ),
    );

    if (source == null) return;
    _log("pickImage source=$source");
    final XFile? picked = await picker.pickImage(source: source);
    if (picked == null) return;
    _log("pickImage picked path=${picked.path}");
    await sendImage(File(picked.path));
  }

  Future<void> sendImage(File file) async {

 if (!_canStart(MediaMode.image)) {
  _log("sendImage blocked by mode=$_mediaMode");
  return;
}

await _resetMedia();
_mediaMode = MediaMode.image;

  try {

    if (targetChar == null) {
      _log("sendImage skipped: targetChar null");
      return;
    }

    _log("sendImage start file=${file.path}");
    await _transportCooldown();
    final compressed =
        await _compressUntilPacketLimit(file);

    // ===== DEBUG IMAGE SIZE =====
    try {
      final decoded =
          img.decodeImage(compressed.bytes);

      if (decoded != null) {
        _log(
          "COMPRESSED IMAGE → "
          "width=${decoded.width} "
          "height=${decoded.height} "
          "bytes=${compressed.bytes.length}"
        );
      } else {
        _log("COMPRESSED IMAGE decode failed");
      }
    } catch (e) {
      _log("dimension log error: $e");
    }

    if (compressed.bytes.isEmpty) {
      _log("sendImage failed: compressed bytes empty");
      return;
    }

    _log(
      "sendImage compressed bytes=${compressed.bytes.length} "
      "ext=${compressed.extension}"
    );

    await transmitImageBytes(
      compressed.bytes,
      extension: compressed.extension,
    );

  } finally {

    /// ✅ ALWAYS executed
    _mediaMode = MediaMode.idle;
  }
}

  Future<_CompressedImageResult> _compressSenderImageWithCv2(File file) async {
    try {
      final nativeCompressed = await _codec2Channel.invokeMethod<Map<dynamic, dynamic>>(
        "compressImageCv2",
        {
          "path": file.path,
          "maxDimension": _maxDimension,
          "targetSizeKb": _targetSizeKb,
          "minQuality": _minQuality,
          "maxQuality": _maxQuality,
          "format": _nativeImageFormat,
        },
      );

      final bytes = nativeCompressed?["bytes"];
      final format = nativeCompressed?["format"]?.toString().toLowerCase();
      if (bytes is Uint8List && bytes.isNotEmpty) {
        _log("sender cv2 compression success bytes=${bytes.length}");
        return _CompressedImageResult(
          bytes: bytes,
          extension: format == "jpg" || format == "jpeg"
              ? "jpg"
              : "webp",
        );
      }
    } catch (e) {
      _log("sender cv2 compression failed: $e");
    }

    // Fallback to Dart pipeline if OpenCV/native compression is unavailable.
    _log("sender compression fallback to Dart AVIF pipeline");
    final fallback = await _whatsappStyleOptimize(file);
    return _CompressedImageResult(bytes: fallback, extension: "avif");
  }
  Future<_CompressedImageResult>
    _compressUntilPacketLimit(File file) async {

  int dimension = _maxDimension;
  int targetKb = _targetSizeKb;

  _CompressedImageResult result =
      await _compressSenderImageWithCv2(file);

  int packets =
      _estimatePacketCount(result.bytes.length);

  _log(
      "INITIAL packets=$packets bytes=${result.bytes.length}");

  int iteration = 0;

  while (packets > _maxAllowedPackets &&
      iteration < 7) {

    iteration++;

    /// progressively stronger compression
    dimension = (dimension * 0.80).round();
    targetKb = (targetKb * 0.70).round();

    if (dimension < 240) dimension = 240;
    if (targetKb < 5) targetKb = 5;

    _log(
        "RECOMPRESS iteration=$iteration "
        "dimension=$dimension targetKb=$targetKb");

    try {
      final native =
          await _codec2Channel.invokeMethod<
              Map<dynamic, dynamic>>(
        "compressImageCv2",
        {
          "path": file.path,
          "maxDimension": dimension,
          "targetSizeKb": targetKb,
          "minQuality": _minQuality,
          "maxQuality": _maxQuality,
          "format": _nativeImageFormat,
        },
      );

      final bytes = native?["bytes"];

      if (bytes is Uint8List &&
          bytes.isNotEmpty) {

        result = _CompressedImageResult(
          bytes: bytes,
          extension: "webp",
        );

        packets =
            _estimatePacketCount(bytes.length);

        _log(
            "AFTER recompress packets=$packets bytes=${bytes.length}");
      }
    } catch (e) {
      _log("adaptive compression error $e");
      break;
    }
  }

  _log(
      "FINAL packets=$packets bytes=${result.bytes.length}");

  return result;
}
  Future<_CompressedImageResult> _compressReceiverImageWithCv2(
    Uint8List bytes,
  ) async {
    try {
      final nativeCompressed = await _codec2Channel.invokeMethod<Map<dynamic, dynamic>>(
        "compressImageBytesCv2",
        {
          "bytes": bytes,
          "maxDimension": _maxDimension,
          "targetSizeKb": _targetSizeKb,
          "minQuality": _minQuality,
          "maxQuality": _maxQuality,
          "format": _nativeImageFormat,
        },
      );

      final outBytes = nativeCompressed?["bytes"];
      final format = nativeCompressed?["format"]?.toString().toLowerCase();
      if (outBytes is Uint8List && outBytes.isNotEmpty) {
        _log("receiver cv2 compression success bytes=${outBytes.length}");
        return _CompressedImageResult(
          bytes: outBytes,
          extension: format == "jpg" || format == "jpeg"
              ? "jpg"
              : "webp",
        );
      }
    } catch (e) {
      _log("receiver cv2 compression failed: $e");
    }

    _log("receiver compression fallback to Dart AVIF pipeline");
    final fallback = await _whatsappStyleOptimizeBytes(bytes);
    return _CompressedImageResult(bytes: fallback, extension: "avif");
  }

  Future<void> transmitImageBytes(
    List<int> bytes, {
    String extension = "avif",
  }) async {
    if (targetChar == null || _isSendingMedia) {
      _log("transmitImageBytes skipped targetChar=${targetChar != null} isSendingMedia=$_isSendingMedia");
      return;
    }

    final id = "IMG_${DateTime.now().millisecondsSinceEpoch}";
    _log("transmitImageBytes id=$id bytes=${bytes.length} ext=$extension");
    final now = DateTime.now().millisecondsSinceEpoch;
    final dir = await getApplicationDocumentsDirectory();
    final file = File("${dir.path}/$id.$extension");
    await file.writeAsBytes(bytes);

    await DatabaseService.insertMessage({
      "id": id,
      "text": file.path,
      "timestamp": now,
      "status": "pending",
      "fromUser": "ME",
      "isImage": 1,
      "retryCount": 0,
      "lastAttempt": 0
    });
    _loadMessagesFromDB();

    _isSendingMedia = true;
    try {
      await _sendImageChunks(id: id, bytes: bytes);
    } catch (_) {
      _log("transmitImageBytes failed id=$id");
      await DatabaseService.updateStatus(id, "failed");
      _loadMessagesFromDB();
    } finally {
      _log("transmitImageBytes end id=$id");
      _isSendingMedia = false;
      _loadMessagesFromDB();
    }
  }

  Future<void> _sendImageChunks({
    required String id,
    required List<int> bytes,
  }) async {
    if (targetChar == null) {
      _log("sendImageChunks skipped: targetChar null id=$id");
      return;
    }

    const int maxPacket = 180;
    const int headerEst = 30;
    const int chunkSize = maxPacket - headerEst; // 150 base64 chars
    const int maxChunkRetry = 5;
    final b64 = base64Encode(bytes);
    final chunks = <String>[];
    for (int i = 0; i < b64.length; i += chunkSize) {
      final end = (i + chunkSize > b64.length) ? b64.length : i + chunkSize;
      chunks.add(b64.substring(i, end));
    }
    final total = chunks.length;
    _log("sendImageChunks start id=$id bytes=${bytes.length} b64=${b64.length} total=$total");
    _isSendingMedia = true;
    _txImageChunks[id] = chunks;
    _mediaChunkSize[id] = chunkSize; // kept for diagnostics
    _mediaTotalChunks[id] = total;
    _mediaChunkType[id] = "IMG_CHUNK_RAW";

    try {
      await _writeRawLine("I|IMG_START|$id|$total");

      for (int i = 0; i < total; i++) {
        final chunk = chunks[i];

        bool chunkDelivered = false;
        for (int attempt = 1; attempt <= maxChunkRetry; attempt++) {
          final key = "$id:$i";
          if (_earlyChunkAcks.remove(key)) {
  _log("img early ack consumed");
  chunkDelivered = true;
  break;
}
          final completer = Completer<void>();
          _chunkAckWaiters[key] = completer;

          await _writeRawLine("I|IMG_CHUNK|$id|$i|$chunk");

          try {
            await completer.future.timeout(const Duration(seconds: 3));
            chunkDelivered = true;
            _log("img chunk ack id=$id seq=$i attempt=$attempt");
            break;
          } catch (_) {
            _log("img chunk timeout id=$id seq=$i attempt=$attempt");
          } finally {
            if (_chunkAckWaiters[key] == completer) {
              _chunkAckWaiters.remove(key);
            }
          }
        }

        if (!chunkDelivered) {
          _log("img chunk delivery failed id=$id seq=$i");
          await DatabaseService.updateStatus(id, "failed");
          _loadMessagesFromDB();
          _txImageChunks.remove(id);
          _mediaChunkSize.remove(id);
          _mediaTotalChunks.remove(id);
          _mediaChunkType.remove(id);
          return;
        }

        await Future.delayed(const Duration(milliseconds: 20));
      }

      final doneCompleter = Completer<void>();
      _doneAckWaiters[id] = doneCompleter;
      await _writeRawLine("I|IMG_DONE|$id|$total");
      await Future.delayed(const Duration(milliseconds: 150));

      try {
        await doneCompleter.future.timeout(const Duration(seconds: 6));
        _log("img done ack id=$id");
        await DatabaseService.updateStatus(id, "delivered");
      } catch (_) {
        _log("img done ack timeout id=$id");
        _txImageChunks.remove(id);
        _mediaChunkSize.remove(id);
        _mediaTotalChunks.remove(id);
        _mediaChunkType.remove(id);
      } finally {
        if (_doneAckWaiters[id] == doneCompleter) {
          _doneAckWaiters.remove(id);
        }
      }
      _loadMessagesFromDB();
    } finally {
      _log("sendImageChunks end id=$id");
      _isSendingMedia = false;
    }
  }

  Future<void> startAudioRecording() async {
  if (!_canStart(MediaMode.recording)) {
  _log("record blocked by mode=$_mediaMode");
  return;
}
  await _resetMedia();
  _mediaMode = MediaMode.recording;

  try {

    if (_isRecordingAudio ||
        _isSendingMedia ||
        !isReady ||
        targetChar == null) {

      _log(
        "startAudioRecording skipped "
        "isRecording=$_isRecordingAudio "
        "isSending=$_isSendingMedia "
        "isReady=$isReady "
        "hasChar=${targetChar != null}"
      );
      return;
    }

    if (!await _audioRecorder.hasPermission()) {
      _log("startAudioRecording skipped: no recorder permission");
      return;
    }

    _clearPttBuffers("start_audio_recording");
    await _transportCooldown();
    await _codec2Channel.invokeMethod(
        "stopRealtimePlayback");

    final dir =
        await getApplicationDocumentsDirectory();

    final id =
        "AUD_${DateTime.now().millisecondsSinceEpoch}";

    _recordingPath =
        "${dir.path}/$id.wav";

    await _audioRecorder.start(
      const RecordConfig(
        encoder: AudioEncoder.wav,
        sampleRate: 8000,
        numChannels: 1,
      ),
      path: _recordingPath!,
    );

    _recordStopTimer?.cancel();

    _recordStopTimer =
        Timer(const Duration(seconds: 15), () {
      if (_isRecordingAudio) {
        stopAudioRecordingAndSend();
      }
    });

    if (mounted) {
      setState(() => _isRecordingAudio = true);
    }

    _log("startAudioRecording started path=$_recordingPath");

  } finally {

    /// ✅ recording mode remains only if active
    if (!_isRecordingAudio) {
      _mediaMode = MediaMode.idle;
    }
  }
}

  Future<void> stopAudioRecordingAndSend() async {

  if (!_isRecordingAudio) {
    _log("stopAudioRecordingAndSend skipped: not recording");
    return;
  }

  try {

    _recordStopTimer?.cancel();

    final recordedPath =
        await _audioRecorder.stop();

    if (mounted) {
      setState(() => _isRecordingAudio = false);
    }

    if (recordedPath == null) {
      _log("stopAudioRecordingAndSend no recorded path");
      return;
    }

    final file = File(recordedPath);

    if (!file.existsSync()) {
      _log(
        "stopAudioRecordingAndSend file missing path=$recordedPath"
      );
      return;
    }

    _log(
      "stopAudioRecordingAndSend file ready path=$recordedPath"
    );

    await transmitAudioFile(file);

  } finally {

    /// ✅ ALWAYS reset media state
    _mediaMode = MediaMode.idle;
  }
}

  Future<void> transmitAudioFile(File wavFile) async {
    if (targetChar == null || _isSendingMedia) {
      _log("transmitAudioFile skipped targetChar=${targetChar != null} isSendingMedia=$_isSendingMedia");
      return;
    }

    final id = "AUD_${DateTime.now().millisecondsSinceEpoch}";
    final now = DateTime.now().millisecondsSinceEpoch;
    final dir = await getApplicationDocumentsDirectory();
    final file = File("${dir.path}/$id.wav");
    await file.writeAsBytes(await wavFile.readAsBytes());

    final wavBytes = await file.readAsBytes();
    final pcmBytes = _extractPcmFromWav(wavBytes);
    final codec2Bytes =
    await _codec2Encode(pcmBytes);
    if (codec2Bytes.isEmpty) {
      _log("transmitAudioFile codec2 encode failed/empty");
      return;
    }
    _log("transmitAudioFile id=$id wav=${wavBytes.length} pcm=${pcmBytes.length} codec2=${codec2Bytes.length}");

    await DatabaseService.insertMessage({
      "id": id,
      "text": file.path,
      "timestamp": now,
      "status": "pending",
      "fromUser": "ME",
      "isImage": 2,
      "retryCount": 0,
      "lastAttempt": 0
    });
    _loadMessagesFromDB();

    await _sendMediaChunks(
      id: id,
      bytes: codec2Bytes,
      chunkType: "AUDIO_CHUNK",
      doneType: "AUDIO_DONE",
    );
  }

  Uint8List _extractPcmFromWav(Uint8List wavBytes) {
    if (wavBytes.length <= 44) return Uint8List(0);
    return Uint8List.sublistView(wavBytes, 44);
  }

  Uint8List _buildWavFromPcm(
    Uint8List pcmBytes, {
    int sampleRate = 8000,
    int channels = 1,
    int bitsPerSample = 16,
  }) {
    final byteRate = sampleRate * channels * bitsPerSample ~/ 8;
    final blockAlign = channels * bitsPerSample ~/ 8;
    final dataSize = pcmBytes.length;
    final fileSize = 36 + dataSize;
    final out = BytesBuilder();

    void wStr(String s) => out.add(ascii.encode(s));
    void w16(int v) => out.add([v & 0xff, (v >> 8) & 0xff]);
    void w32(int v) => out.add([
          v & 0xff,
          (v >> 8) & 0xff,
          (v >> 16) & 0xff,
          (v >> 24) & 0xff,
        ]);

    wStr("RIFF");
    w32(fileSize);
    wStr("WAVE");
    wStr("fmt ");
    w32(16);
    w16(1);
    w16(channels);
    w32(sampleRate);
    w32(byteRate);
    w16(blockAlign);
    w16(bitsPerSample);
    wStr("data");
    w32(dataSize);
    out.add(pcmBytes);

    return out.toBytes();
  }
  
  Future<Uint8List> _codec2Encode(Uint8List pcmBytes) async {
    try {
      final encoded = await _codec2Channel.invokeMethod<Uint8List>(
        "encodePcm",
        {"pcm": pcmBytes},
      );
      return encoded ?? Uint8List(0);
    } catch (e) {
      _log("codec2 encode error: $e");
      return Uint8List(0);
    }
  }

  Future<Uint8List> _codec2Decode(Uint8List codec2Bytes) async {
    try {
      final decoded = await _codec2Channel.invokeMethod<Uint8List>(
        "decodeCodec2",
        {"codec2": codec2Bytes},
      );
      return decoded ?? Uint8List(0);
    } catch (e) {
      _log("codec2 decode error: $e");
      return Uint8List(0);
    }
  }
 
  

  Future<void> _writeRawLine(String line) async {
    final payload = utf8.encode("$line\n");
    _writeQueue = _writeQueue.then((_) async {
      if (targetChar == null) {
        _log("writeRawLine skipped: targetChar null");
        return;
      }
      await targetChar!.write(
        payload,
        withoutResponse: false,
      );
      _log("tx raw=$line");
    }).catchError((e) {
      _log("writeRawLine error: $e");
    });
    await _writeQueue;
  }

  Future<void> _sendMediaChunks({
    required String id,
    required List<int> bytes,
    required String chunkType,
    required String doneType,
  }) async {
    if (targetChar == null) {
      _log("sendMediaChunks skipped: targetChar null id=$id");
      return;
    }

    const int chunkSize=120;

    const int maxChunkRetry = 5;
    final total = (bytes.length / chunkSize).ceil();
    _log("sendMediaChunks start id=$id type=$chunkType done=$doneType bytes=${bytes.length} total=$total");
    _isSendingMedia = true;
    _mediaCache[id] = bytes;
    _mediaChunkSize[id] = chunkSize;
    _mediaTotalChunks[id] = total;
    _mediaChunkType[id] = chunkType;

    try {
      for (int i = 0; i < total; i++) {
        int start = i * chunkSize;
        int end = start + chunkSize;
        if (end > bytes.length) end = bytes.length;
        final chunk = bytes.sublist(start, end);

        bool chunkDelivered = false;
        for (int attempt = 1;
     attempt <= maxChunkRetry;
     attempt++) {

  final key = "$id:$i";

  /// ✅ EARLY ACK CHECK FIRST
  if (_earlyChunkAcks.remove(key)) {
    _log("early ack consumed id=$id seq=$i");
    chunkDelivered = true;
    break;
  }

  /// ✅ ONLY ONE CHUNK AT A TIME
  while (_chunkInFlight) {
    await Future.delayed(
        const Duration(milliseconds: 5));
  }

  _chunkInFlight = true;

  final completer = Completer<void>();
  _chunkAckWaiters[key] = completer;

  await _writeRawLine(
    "A|CHUNK|$id|$i|$total|${base64Encode(chunk)}"
  );

  try {
    await completer.future
        .timeout(const Duration(seconds: 3));

    chunkDelivered = true;

    _log(
      "chunk ack id=$id seq=$i attempt=$attempt"
    );

    break;

  } catch (_) {

    _log(
      "chunk timeout id=$id seq=$i attempt=$attempt"
    );

  } finally {

    _chunkInFlight = false;

    if (_chunkAckWaiters[key] ==
        completer) {
      _chunkAckWaiters.remove(key);
    }
  }
}

        if (!chunkDelivered) {
          _log("chunk delivery failed id=$id seq=$i");
          await DatabaseService.updateStatus(id, "failed");
          _loadMessagesFromDB();
          _mediaCache.remove(id);
          _mediaChunkSize.remove(id);
          _mediaTotalChunks.remove(id);
          _mediaChunkType.remove(id);
          return;
        }

        await Future.delayed(const Duration(milliseconds: 20));
      }

      final doneCompleter = Completer<void>();
      _doneAckWaiters[id] = doneCompleter;
      await _writeRawLine(
"A|DONE|$id|$total"
);

      try {
        await doneCompleter.future.timeout(const Duration(seconds: 6));
        _log("done ack id=$id");
        await DatabaseService.updateStatus(id, "delivered");
      } catch (_) {
        _log("done ack timeout id=$id");
        _mediaCache.remove(id);
        _mediaChunkSize.remove(id);
        _mediaTotalChunks.remove(id);
        _mediaChunkType.remove(id);
      } finally {
        if (_doneAckWaiters[id] == doneCompleter) {
          _doneAckWaiters.remove(id);
        }
      }
      _loadMessagesFromDB();
    } finally {
      _log("sendMediaChunks end id=$id");
      _isSendingMedia = false;
    }
  }

  
  // ===============================
  // RETRY ENGINE
  // ===============================
    void _startRetryEngine() {
  _retryTimer = Timer.periodic(const Duration(seconds: 3), (timer) async {

    if (targetChar == null || !isReady) return;
    if (_isSendingMedia) return;

    final pending = await DatabaseService.getPendingMessages();
    if (pending.isEmpty) return;

    final msg = pending.first;

    final now = DateTime.now().millisecondsSinceEpoch;
    final lastAttempt = msg["lastAttempt"] ?? 0;
    final retryCount = msg["retryCount"] ?? 0;

    // Stop retrying after 5 attempts
    if (retryCount >= 5) {
      await DatabaseService.updateStatus(msg["id"], "failed");
      _loadMessagesFromDB();
      return;
    }

    // Wait 6 seconds before next retry
    if (now - lastAttempt < 6000) return;

    _log("retry attempt=${retryCount + 1} id=${msg["id"]} type=${msg["isImage"]}");

    if (msg["isImage"] == 1) {
      await resendImage(msg["id"], msg["text"]);
    } else if (msg["isImage"] == 2) {
      await resendAudio(msg["id"], msg["text"]);
    } else {
      await resendText(msg["id"], msg["text"], msg["timestamp"]);
    }

    await DatabaseService.markAttempt(msg["id"]);

    _loadMessagesFromDB();
  });
}
Future<void> resendText(String id, String text, int timestamp) async {
  _log("resendText id=$id");

  await _writeRawLine(
    "T|MSG|$id|$timestamp|$text"
  );
}
  Future<void> resendImage(String id, String path) async {
  _log("resendImage id=$id path=$path");

  final file = File(path);
  if (!file.existsSync()) return;

  final bytes = await file.readAsBytes();
  try {
    await _sendImageChunks(id: id, bytes: bytes);
  } catch (_) {
    _log("resendImage failed id=$id");
    await DatabaseService.updateStatus(id, "failed");
    _loadMessagesFromDB();
  } finally {
    _loadMessagesFromDB();
  }
}

  Future<void> resendAudio(String id, String path) async {
  _log("resendAudio id=$id path=$path");
  final file = File(path);
  if (!file.existsSync()) return;

  final wavBytes = await file.readAsBytes();
  final pcmBytes = _extractPcmFromWav(wavBytes);
  final bytes = await _codec2Encode(pcmBytes);
  if (bytes.isEmpty) {
    _log("resendAudio failed id=$id codec2 empty");
    return;
  }
  await _sendMediaChunks(
    id: id,
    bytes: bytes,
    chunkType: "AUDIO_CHUNK",
    doneType: "AUDIO_DONE",
  );
}

  void _startImageCleanupEngine() {
    _imageCleanupTimer =
        Timer.periodic(const Duration(seconds: 10), (_) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final staleAudioIds = _audioLastSeenMs.entries
          .where((e) => now - e.value > 30000)
          .map((e) => e.key)
          .toList();

      for (final id in staleAudioIds) {
        audioBuffer.remove(id);
        audioTotal.remove(id);
        _audioLastSeenMs.remove(id);
      }
      if (staleAudioIds.isNotEmpty) {
        _log("cleanup stale audio ids=${staleAudioIds.length}");
      }

      final staleImageIds = _imageLastSeenMs.entries
          .where((e) => now - e.value > 30000)
          .map((e) => e.key)
          .toList();

      for (final id in staleImageIds) {
        _imageBuffer.remove(id);
        _imageTotal.remove(id);
        _imageLastSeenMs.remove(id);
        if (_activeIncomingImageId == id) {
          _activeIncomingImageId = null;
        }
      }
      if (staleImageIds.isNotEmpty) {
        _log("cleanup stale image ids=${staleImageIds.length}");
      }
    });
  }

  Future<void> _onImageComplete(String id, List<int> fullBytes) async {
    _log("onImageComplete id=$id bytes=${fullBytes.length}");
    final alreadySaved = await DatabaseService.messageExists(id);
    if (alreadySaved) return;

    final optimized = await _compressReceiverImageWithCv2(
      Uint8List.fromList(fullBytes),
    );
    if (optimized.bytes.isEmpty) return;
    final dir = await getApplicationDocumentsDirectory();
    final file = File("${dir.path}/$id.${optimized.extension}");
    await file.writeAsBytes(optimized.bytes);
    _log("image saved id=$id path=${file.path} bytes=${optimized.bytes.length}");

    await DatabaseService.insertMessage({
      "id": id,
      "text": file.path,
      "timestamp": DateTime.now().millisecondsSinceEpoch,
      "status": "delivered",
      "fromUser": "REMOTE",
      "isImage": 1
    });

    await NotificationService.instance.showMessage(
      title: widget.device.platformName.isEmpty
          ? "Image received"
          : widget.device.platformName,
      body: "Image received",
    );

    _loadMessagesFromDB();
  }

  Future<void> _onNotifyData(List<int> data) async {
  _log("notify bytes=${data.length}");

  _incomingBuffer +=
      utf8.decode(data, allowMalformed: true);

  while (true) {

    final newline =
      _incomingBuffer.indexOf('\n');

  /// wait until FULL frame exists
  if (newline <= 0) break;

  final frame =
      _incomingBuffer.substring(0, newline);

  _incomingBuffer =
      _incomingBuffer.substring(newline + 1);

  final line = frame.trim();

  if (line.isEmpty) continue;

  await _dispatchFrame(line);


  }

  /// safety cleanup
  if (_incomingBuffer.length > 10000) {
    _log(
        "dropping oversized partial buffer size=${_incomingBuffer.length}");
    _incomingBuffer = "";
  }
}

  Future<void> _handleImagePipePacket(String line) async {
    final parts = line.split("|");
    if (parts.isEmpty) return;
    final type = parts[0];

    if (type == "IMG_START") {
      if (parts.length < 3) return;
      final id = parts[1];
      final total = int.tryParse(parts[2]);
      if (id.isEmpty || total == null || total <= 0) return;
      _activeIncomingImageId = id;
      _imageBuffer[id] = List.generate(total, (_) => "");
      _imageTotal[id] = total;
      _imageLastSeenMs[id] = DateTime.now().millisecondsSinceEpoch;
      _log("IMG_START id=$id total=$total");
      return;
    }

    if (type == "IMG_CHUNK") {
      if (parts.length < 4) return;
      final id = parts[1];
      final seq = int.tryParse(parts[2]);
      final payload = parts[3];
      if (id.isEmpty || seq == null) return;

      final total = _imageTotal[id];
      if (total == null || total <= 0 || seq < 0 || seq >= total) return;

      final alreadySaved = await DatabaseService.messageExists(id);
      if (alreadySaved) {
        await _writeRawLine(
"I|CACK|$id|$seq"
);
        return;
      }

      _imageBuffer.putIfAbsent(id, () => List.generate(total, (_) => ""));
      if (_imageBuffer[id]!.length != total) {
        _imageBuffer[id] = List.generate(total, (_) => "");
      }
      _imageLastSeenMs[id] = DateTime.now().millisecondsSinceEpoch;

      if (_imageBuffer[id]![seq].isEmpty) {
        _imageBuffer[id]![seq] = payload;
      }

      await _writeRawLine(
  "I|CACK|$id|$seq"
);
      return;
    }

    if (type == "IMG_DONE") {
      if (parts.length < 3) return;
      final id = parts[1];
      final total = int.tryParse(parts[2]);
      if (id.isEmpty || total == null || total <= 0) return;

      if (!_imageBuffer.containsKey(id) || _imageBuffer[id]!.length != total) {
        return;
      }

      final missing = <int>[];
      for (int i = 0; i < total; i++) {
        if (_imageBuffer[id]![i].isEmpty) {
          missing.add(i);
        }
      }

      if (missing.isNotEmpty) {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final retryMap = _cnakRetryCount.putIfAbsent(id, () => {});
        final lastMap = _cnakLastMs.putIfAbsent(id, () => {});
        for (final m in missing) {
          final attempts = retryMap[m] ?? 0;
          final last = lastMap[m] ?? 0;
          if (attempts >= 3) continue;
          if (nowMs - last < 500) continue;
          await _writeRawLine(
  "I|CNAK|$id|$m"
);
          retryMap[m] = attempts + 1;
          lastMap[m] = nowMs;
        }
        return;
      }

      final b64 = _imageBuffer[id]!.join();
      String padded = b64;
      final mod = padded.length % 4;
      if (mod != 0) {
        padded += "=" * (4 - mod);
      }

      List<int> fullBytes;
      try {
        fullBytes = base64Decode(padded);
      } catch (_) {
        return;
      }

      _imageBuffer.remove(id);
      _imageTotal.remove(id);
      _imageLastSeenMs.remove(id);
      if (_activeIncomingImageId == id) {
        _activeIncomingImageId = null;
      }
      _cnakRetryCount.remove(id);
      _cnakLastMs.remove(id);

      await _onImageComplete(id, fullBytes);
      await _writeRawLine(
"I|DACK|$id"
);
      _loadMessagesFromDB();
    }
  }

 

  // ===============================
  // LOAD FROM DATABASE
  // ===============================

  Future<void> _playAudio(String path) async {
    await _audioPlayer.stop();
    await _audioPlayer.play(DeviceFileSource(path));
  }

 Future<void> _loadMessagesFromDB() async {
  final data = await DatabaseService.getAllMessages();
  _log("loadMessages count=${data.length}");

  if (!mounted) return;

  setState(() {
    chatMessages.clear();

    for (var msg in data) {

      final mediaType = msg["isImage"] ?? 0;
      final bool isImage = mediaType == 1;
      final bool isAudio = mediaType == 2;

      chatMessages.add(
        GestureDetector(
          onLongPress: () => _confirmDelete(msg["id"]),
          child: MessageBubble(
            content: msg["text"],     // ✅ changed from text:
            isImage: isImage,
            isAudio: isAudio,
            isMe: msg["fromUser"] == "ME",
            time: DateTime.fromMillisecondsSinceEpoch(msg["timestamp"]),
            status: msg["status"],
            onPlayAudio: isAudio ? () => _playAudio(msg["text"]) : null,
          ),
        ),
      );
    }
  });

  Future.delayed(const Duration(milliseconds: 200), () {
    if (_scrollController.hasClients) {
      _scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
      );
    }
  });
}

 

  // ===============================
  // DELETE MESSAGE
  // ===============================

  void _confirmDelete(String id) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text("Delete Message"),
        content: const Text(
            "This message will be permanently deleted and cannot be recovered."),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text("Cancel")),
          TextButton(
              onPressed: () async {
                await DatabaseService.deleteMessage(id);
                Navigator.pop(context);
                _loadMessagesFromDB();
              },
              child: const Text("Delete")),
        ],
      ),
    );
  }

  // ===============================
  // BLE CONNECTION
  // ===============================

  Future<void> _initConnection() async {
    _log("initConnection start device=${widget.device.remoteId.str}");
    _connectionSubscription =
        widget.device.connectionState.listen((state) {
      _log("connectionState=$state hasChar=${targetChar != null}");
      if (mounted) {
        setState(() =>
            isReady = (state == BluetoothConnectionState.connected &&
                targetChar != null));
      }
    });

    try {
      await widget.device.connect(autoConnect: false).catchError((_) {});
      _log("device connect attempted");
      await widget.device.requestMtu(247);
      _log("mtu requested 247");
      

      List<BluetoothService> services =
          await widget.device.discoverServices();

      for (var service in services) {
        if (service.uuid.toString().toLowerCase() ==
            "12345678-1234-1234-1234-1234567890ab") {
          for (var char in service.characteristics) {
            if (char.uuid.toString().toLowerCase() ==
                "abcd1234-5678-1234-5678-abcdef123456") {

              targetChar = char;
              await char.setNotifyValue(true);

              _notifySubscription =
                  char.onValueReceived.listen((data) async {
                await _onNotifyData(data);
              });

              if (mounted) setState(() => isReady = true);
              _log("target characteristic ready uuid=${char.uuid}");
            }
          }
        }
      }
    } catch (e) {
      _log("connection error: $e");
    }
  }

  // ===============================
  // SEND MESSAGE
  // ===============================

  Future<void> sendMessage() async {

    if (targetChar == null || controller.text.trim().isEmpty) {
      _log("sendMessage skipped hasChar=${targetChar != null} empty=${controller.text.trim().isEmpty}");
      return;
    }

    final trimmed = controller.text.trim();
    controller.clear();

    String id =
        "${DateTime.now().millisecondsSinceEpoch}_${widget.device.remoteId.str}";

   


    final message = {
      "type": "MSG",
      "id": id,
      "text": trimmed,
      
      "ts": DateTime.now().millisecondsSinceEpoch
    };

    await DatabaseService.insertMessage({
      "id": id,
      "text": trimmed,
      
      "timestamp": message["ts"],
      "status": "pending",
      "fromUser": "ME"
    });

    await _writeRawLine(
"T|MSG|$id|${message["ts"]}|$trimmed"
);
    _log("sendMessage id=$id textLen=${trimmed.length}");

    _loadMessagesFromDB();
}
  // ===============================
  // UI
  // ===============================

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.device.platformName),
            Text(
              isReady ? "Ready to Transmit" : "Syncing...",
              style: TextStyle(
                fontSize: 12,
                color: isReady ? Colors.green : Colors.red,
              ),
            ),
          ],
        ),
      ),
      body: Column(
        children: [
          Expanded(
            child: ListView.builder(
              controller: _scrollController,
              reverse: true,
              padding: const EdgeInsets.symmetric(
                  horizontal: 10, vertical: 20),
              itemCount: chatMessages.length,
              itemBuilder: (context, index) =>
                  chatMessages[index],
            ),
          ),
          _buildInputArea(),
        ],
      ),
    );
  }

  Future<void> _toggleRealtimeTalk() async {
    if (_isRealtimeTalking) {
      await _stopRealtimeTalk();
    } else {
      await _startRealtimeTalk();
    }
  }

  Future<void> _startRealtimeTalk() async {
    if (!_canStart(MediaMode.ptt)) {
  _log("ptt blocked by mode=$_mediaMode");
  return;
}
  await _resetMedia();
  _mediaMode = MediaMode.ptt;

  try {

    if (_isRealtimeTalking ||
        _isRecordingAudio ||
        !isReady ||
        targetChar == null) {

      _log(
        "startRealtimeTalk skipped "
        "talking=$_isRealtimeTalking "
        "recording=$_isRecordingAudio "
        "isReady=$isReady "
        "hasChar=${targetChar != null}"
      );
      return;
    }

    if (!await _audioRecorder.hasPermission()) {
      _log("startRealtimeTalk skipped: no recorder permission");
      return;
    }
    await _transportCooldown();
    await _writeRawLine(
  "R|RT_START"
);

/// ============================
/// RADIO + CODEC WARMUP
/// ============================

await Future.delayed(
    const Duration(milliseconds: 180));

for (int i = 0; i < 3; i++) {
  final silent =
      await _codec2Encode(_silentPcmFrame());

  if (silent.isNotEmpty) {
  await _writeRawLine(
    "R|RT_AUDIO|${base64Encode(silent)}"
  );
}

  await Future.delayed(
      const Duration(milliseconds: 20));
}
    final stream =
        await _audioRecorder.startStream(
      const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 8000,
        numChannels: 1,
      ),
    );

    _realtimePttSubscription =
        stream.listen((chunk) async {

      final encoded =
          await _codec2Encode(
              Uint8List.fromList(chunk));

      if (encoded.isEmpty) return;

      await _writeRawLine(
  "R|RT_AUDIO|${base64Encode(encoded)}"
);
    });

    if (mounted) {
      setState(() =>
          _isRealtimeTalking = true);
    }

    _log("startRealtimeTalk started");

  } finally {

    /// ✅ stay in PTT only if really active
    if (!_isRealtimeTalking) {
      _mediaMode = MediaMode.idle;
    }
  }
}

  Future<void> _stopRealtimeTalk() async {

  if (!_isRealtimeTalking) {
    _log("stopRealtimeTalk skipped: not active");
    return;
  }

  try {

    await _realtimePttSubscription?.cancel();
    _realtimePttSubscription = null;

    await _audioRecorder.stop();

    await _writeRawLine(
"R|RT_STOP"
);

    if (mounted) {
      setState(() =>
          _isRealtimeTalking = false);
    }

    _log("stopRealtimeTalk completed");

  } finally {

    /// ✅ always unlock media system
    _mediaMode = MediaMode.idle;
  }
}

  Widget _buildInputArea() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        border:
            Border(top: BorderSide(color: Colors.grey.shade300)),
      ),
      child: SafeArea(
        child: Row(
          children: [
              IconButton(
                icon: const Icon(Icons.image),
               onPressed: (isReady && _mediaMode == MediaMode.idle) ? pickImage : null,
              ),
              GestureDetector(
                onLongPressStart:
    (isReady && _mediaMode == MediaMode.idle)
                    ? (_) async {
                        _log("mic long-press start");
                        await startAudioRecording();
                      }
                    : null,
                onLongPressEnd: (isReady && !_isRealtimeTalking)
                    ? (_) async {
                        _log("mic long-press end");
                        await stopAudioRecordingAndSend();
                      }
                    : null,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Icon(
                    _isRecordingAudio ? Icons.mic : Icons.mic_none,
                    color: _isRecordingAudio ? Colors.red : Colors.black54,
                    size: 28,
                  ),
                ),
              ),
              IconButton(
                icon: Icon(_isRealtimeTalking ? Icons.hearing_disabled : Icons.record_voice_over),
                color: _isRealtimeTalking ? Colors.orange : null,
                onPressed:
    (isReady &&
     (_mediaMode == MediaMode.idle ||
      _mediaMode == MediaMode.ptt)) ? _toggleRealtimeTalk : null,
              ),
            Expanded(
              child: TextField(
                controller: controller,
                decoration: InputDecoration(
                  hintText: "Enter Radio Message...",
                  filled: true,
                  fillColor: Colors.grey.shade100,
                  border: OutlineInputBorder(
                    borderRadius:
                        BorderRadius.circular(25),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            CircleAvatar(
              backgroundColor:
                  isReady ? Colors.blue : Colors.grey,
              child: IconButton(
                icon: const Icon(Icons.send,
                    color: Colors.white),
                onPressed: isReady ? sendMessage : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class MessageBubble extends StatelessWidget {
  final String content;      // text OR image path
  final bool isImage;
  final bool isAudio;
  final bool isMe;
  final DateTime time;
  final String status;
  final VoidCallback? onPlayAudio;

  const MessageBubble({
    required this.content,
    required this.isImage,
    required this.isAudio,
    required this.isMe,
    required this.time,
    required this.status,
    this.onPlayAudio,
    super.key,
  });

  @override
  Widget build(BuildContext context) {

    Widget messageWidget;

    if (isImage) {
      final lower = content.toLowerCase();
      messageWidget = ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: GestureDetector(
          onTap: () {
            final state =
                context.findAncestorStateOfType<_ChatScreenState>();

            if (state == null) return;

            final images = state._getAllChatImages();
            final index = images.indexOf(content);

            Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => FullscreenImageView(
                  images: images,
                  initialIndex: index,
                ),
              ),
            );
          },
          child: lower.endsWith('.avif')
              ? AvifImage.file(
                  File(content),
                  width: 200,
                  fit: BoxFit.cover,
                )
              : Image.file(
                  File(content),
                  width: 200,
                  fit: BoxFit.cover,
                ),
        ),
      );
    } else if (isAudio) {
      messageWidget = InkWell(
        onTap: onPlayAudio,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.play_circle_fill,
              color: isMe ? Colors.white : Colors.black87,
            ),
            const SizedBox(width: 8),
            Text(
              "Audio Message",
              style: TextStyle(
                color: isMe ? Colors.white : Colors.black87,
              ),
            ),
          ],
        ),
      );
    } else {
      messageWidget = Text(
        content,
        style: TextStyle(
          color: isMe ? Colors.white : Colors.black87,
        ),
      );
    }

    return Align(
      alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
      child: UnconstrainedBox(
        child: Container(
          constraints: BoxConstraints(
              maxWidth: MediaQuery.of(context).size.width * 0.7),
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: isMe ? Colors.blue : Colors.grey.shade300,
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(16),
              topRight: const Radius.circular(16),
              bottomLeft: Radius.circular(isMe ? 16 : 0),
              bottomRight: Radius.circular(isMe ? 0 : 16),
            ),
          ),
          child: Column(
            crossAxisAlignment:
                isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
            children: [
              messageWidget,
              const SizedBox(height: 6),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    "🕒 ${time.hour}:${time.minute.toString().padLeft(2, '0')}",
                    style: TextStyle(
                      fontSize: 11,
                      color: isMe ? Colors.white70 : Colors.black54,
                    ),
                  ),
                  if (isMe) ...[
                    const SizedBox(width: 4),
                    Icon(
                      status == "pending"
                          ? Icons.access_time
                          : status == "failed"
                              ? Icons.error
                              : Icons.done_all,
                      size: 14,
                      color: status == "pending"
                          ? Colors.white70
                          : status == "failed"
                              ? Colors.redAccent
                              : Colors.lightBlueAccent,
                    ),
                  ]
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CompressedImageResult {
  final Uint8List bytes;
  final String extension;

  const _CompressedImageResult({
    required this.bytes,
    required this.extension,
  });
}

class FullscreenImageView extends StatefulWidget {
  final List<String> images;
  final int initialIndex;

  const FullscreenImageView({
    required this.images,
    required this.initialIndex,
    super.key,
  });

  @override
  State<FullscreenImageView> createState() =>
      _FullscreenImageViewState();
}

class _FullscreenImageViewState
    extends State<FullscreenImageView> {

  late PageController _controller;
  late int currentIndex;

  @override
  void initState() {
    super.initState();
    currentIndex = widget.initialIndex;
    _controller =
        PageController(initialPage: currentIndex);
  }

  Widget _buildImage(String path) {
    final lower = path.toLowerCase();

    final imageWidget = lower.endsWith('.avif')
        ? AvifImage.file(File(path))
        : Image.file(File(path));

    return InteractiveViewer(
      minScale: 1,
      maxScale: 5,
      child: Center(child: imageWidget),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          "${currentIndex + 1}/${widget.images.length}",
        ),
      ),
      body: PageView.builder(
        controller: _controller,
        itemCount: widget.images.length,
        onPageChanged: (i) {
          setState(() => currentIndex = i);
        },
        itemBuilder: (context, index) {
          return _buildImage(
              widget.images[index]);
        },
      ),
    );
  }
}