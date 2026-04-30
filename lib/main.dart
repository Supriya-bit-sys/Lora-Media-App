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
  image,
}

class _TransportPacket {
  const _TransportPacket({
    required this.type,
    required this.header,
    required this.payload,
  });

  final int type;
  final Uint8List header;
  final Uint8List payload;
}

class _PacketReader {
  _PacketReader(this.bytes);

  final Uint8List bytes;
  int _offset = 0;

  int readUint8() => bytes[_offset++];

  int readUint16() {
    final value = bytes[_offset] | (bytes[_offset + 1] << 8);
    _offset += 2;
    return value;
  }

  int readUint32() {
    final value = bytes[_offset] |
        (bytes[_offset + 1] << 8) |
        (bytes[_offset + 2] << 16) |
        (bytes[_offset + 3] << 24);
    _offset += 4;
    return value & 0xFFFFFFFF;
  }

  int readUint64() {
    var value = 0;
    for (int i = 0; i < 8; i++) {
      value |= bytes[_offset + i] << (8 * i);
    }
    _offset += 8;
    return value;
  }

  String readString8() {
    final length = readUint8();
    final out = utf8.decode(bytes.sublist(_offset, _offset + length));
    _offset += length;
    return out;
  }
}

class _GatewayPeer {
  const _GatewayPeer({
    required this.id,
    required this.name,
    required this.attached,
    required this.keyKnown,
    required this.selected,
  });

  final int id;
  final String name;
  final bool attached;
  final bool keyKnown;
  final bool selected;
}

const int _gatewayTransportMagicLo = 0xB5;
const int _gatewayTransportMagicHi = 0x62;
const int _gatewayTransportVersion = 1;
const int _gatewayTransportPrefixBytes = 11;
const int _gatewayPacketDiscoverReq = 18;
const int _gatewayPacketPeerItem = 19;
const int _gatewayPacketPeerDone = 20;
const int _gatewayPacketSelectPeerReq = 21;
const int _gatewayPacketSelectPeerResp = 22;
const int _gatewayPacketStatus = 23;

Uint8List _gatewayString8(String value) {
  final bytes = utf8.encode(value);
  if (bytes.length > 255) {
    throw ArgumentError("string too long for transport header");
  }
  return Uint8List.fromList([bytes.length, ...bytes]);
}

int _gatewayCrc32(List<int> bytes) {
  const int polynomial = 0xEDB88320;
  int crc = 0xFFFFFFFF;
  for (final b in bytes) {
    crc ^= (b & 0xFF);
    for (int i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? ((crc >> 1) ^ polynomial) : (crc >> 1);
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

Uint8List _buildGatewayTransportPacket({
  required int type,
  Uint8List? header,
  Uint8List? payload,
}) {
  final headerBytes = header ?? Uint8List(0);
  final payloadBytes = payload ?? Uint8List(0);
  final crcInput = BytesBuilder(copy: false)
    ..add([
      _gatewayTransportVersion,
      type,
      headerBytes.length,
      payloadBytes.length & 0xFF,
      (payloadBytes.length >> 8) & 0xFF,
    ])
    ..add(headerBytes)
    ..add(payloadBytes);
  final crc = _gatewayCrc32(crcInput.takeBytes());

  return Uint8List.fromList([
    _gatewayTransportMagicLo,
    _gatewayTransportMagicHi,
    _gatewayTransportVersion,
    type,
    headerBytes.length,
    payloadBytes.length & 0xFF,
    (payloadBytes.length >> 8) & 0xFF,
    crc & 0xFF,
    (crc >> 8) & 0xFF,
    (crc >> 16) & 0xFF,
    (crc >> 24) & 0xFF,
    ...headerBytes,
    ...payloadBytes,
  ]);
}

_TransportPacket? _decodeGatewayTransportPacket(Uint8List packetBytes) {
  if (packetBytes.length < _gatewayTransportPrefixBytes) return null;
  if (packetBytes[0] != _gatewayTransportMagicLo ||
      packetBytes[1] != _gatewayTransportMagicHi) {
    return null;
  }

  final version = packetBytes[2];
  final type = packetBytes[3];
  final headerLen = packetBytes[4];
  final payloadLen = packetBytes[5] | (packetBytes[6] << 8);
  final expectedTotal = _gatewayTransportPrefixBytes + headerLen + payloadLen;
  if (version != _gatewayTransportVersion || packetBytes.length != expectedTotal) {
    return null;
  }

  final expectedCrc = packetBytes[7] |
      (packetBytes[8] << 8) |
      (packetBytes[9] << 16) |
      (packetBytes[10] << 24);
  final crcInput = BytesBuilder(copy: false)
    ..add(packetBytes.sublist(2, 7))
    ..add(packetBytes.sublist(
      _gatewayTransportPrefixBytes,
      _gatewayTransportPrefixBytes + headerLen,
    ))
    ..add(packetBytes.sublist(
      _gatewayTransportPrefixBytes + headerLen,
      expectedTotal,
    ));
  if (_gatewayCrc32(crcInput.takeBytes()) != expectedCrc) {
    return null;
  }

  final headerStart = _gatewayTransportPrefixBytes;
  final payloadStart = headerStart + headerLen;
  return _TransportPacket(
    type: type,
    header: Uint8List.sublistView(packetBytes, headerStart, payloadStart),
    payload: Uint8List.sublistView(packetBytes, payloadStart, expectedTotal),
  );
}

String _conversationIdFor({
  required String deviceId,
  required int peerId,
}) {
  return "gateway:$deviceId|peer:$peerId";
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
      appBar: AppBar(title: const Text("Heltec Gateways")),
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
                        MaterialPageRoute(
                          builder: (_) => GatewayPeerScreen(device: r.device),
                        ),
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
        label: Text(_isScanning ? "Scanning..." : "Search Heltec"),
        icon: const Icon(Icons.bluetooth_searching),
      ),
    );
  }
}

class GatewayPeerScreen extends StatefulWidget {
  const GatewayPeerScreen({required this.device, super.key});

  final BluetoothDevice device;

  @override
  State<GatewayPeerScreen> createState() => _GatewayPeerScreenState();
}

class _GatewayPeerScreenState extends State<GatewayPeerScreen> {
  BluetoothCharacteristic? _targetChar;
  StreamSubscription<List<int>>? _notifySubscription;
  StreamSubscription<BluetoothConnectionState>? _connectionSubscription;
  final List<int> _incomingPacketBuffer = [];
  final List<_GatewayPeer> _peers = [];
  final Completer<void> _readyCompleter = Completer<void>();
  Completer<List<_GatewayPeer>>? _discoverCompleter;
  Completer<_GatewayPeer?>? _selectCompleter;
  bool _isReady = false;
  bool _isDiscovering = false;
  int? _selectedPeerId;
  String? _selectedPeerName;
  bool _disconnectOnDispose = true;
  bool _ownsConnection = false;
  Future<void> _writeQueue = Future.value();

  @override
  void initState() {
    super.initState();
    _initConnection();
  }

  @override
  void dispose() {
    _notifySubscription?.cancel();
    _connectionSubscription?.cancel();
    if (_disconnectOnDispose && _ownsConnection) {
      widget.device.disconnect();
    }
    super.dispose();
  }

  Future<void> _initConnection() async {
    _connectionSubscription = widget.device.connectionState.listen((state) {
      if (!mounted) return;
      setState(() {
        _isReady = state == BluetoothConnectionState.connected && _targetChar != null;
      });
    });

    try {
      final state = await widget.device.connectionState.first;
      if (state != BluetoothConnectionState.connected) {
        await widget.device.connect(autoConnect: false);
        _ownsConnection = true;
      }
      await widget.device.requestMtu(247);
      final services = await widget.device.discoverServices();

      for (final service in services) {
        if (service.uuid.toString().toLowerCase() !=
            "12345678-1234-1234-1234-1234567890ab") {
          continue;
        }
        for (final characteristic in service.characteristics) {
          if (characteristic.uuid.toString().toLowerCase() !=
              "abcd1234-5678-1234-5678-abcdef123456") {
            continue;
          }
          _targetChar = characteristic;
          await characteristic.setNotifyValue(true);
          _notifySubscription = characteristic.onValueReceived.listen(_onNotifyData);
        }
      }
    } finally {
      if (!_readyCompleter.isCompleted) {
        _readyCompleter.complete();
      }
      if (mounted) {
        setState(() {
          _isReady = _targetChar != null;
        });
      }
    }
  }

  Future<void> _writeTransportPacket(Uint8List packet) async {
    _writeQueue = _writeQueue.then((_) async {
      if (_targetChar == null) return;
      int offset = 0;
      while (offset < packet.length) {
        final end = (offset + 230 > packet.length) ? packet.length : offset + 230;
        final chunk = Uint8List.sublistView(packet, offset, end);
        await _targetChar!.write(chunk, withoutResponse: false);
        offset = end;
      }
    });
    await _writeQueue;
  }

  Future<void> _onNotifyData(List<int> data) async {
    _incomingPacketBuffer.addAll(data);

    while (true) {
      if (_incomingPacketBuffer.length < _gatewayTransportPrefixBytes) return;

      if (_incomingPacketBuffer[0] != _gatewayTransportMagicLo ||
          _incomingPacketBuffer[1] != _gatewayTransportMagicHi) {
        _incomingPacketBuffer.removeAt(0);
        continue;
      }

      final headerLen = _incomingPacketBuffer[4];
      final payloadLen = _incomingPacketBuffer[5] | (_incomingPacketBuffer[6] << 8);
      final totalLen = _gatewayTransportPrefixBytes + headerLen + payloadLen;
      if (totalLen <= 0 || totalLen > 8192) {
        _incomingPacketBuffer.clear();
        return;
      }
      if (_incomingPacketBuffer.length < totalLen) return;

      final packetBytes = Uint8List.fromList(
        _incomingPacketBuffer.sublist(0, totalLen),
      );
      _incomingPacketBuffer.removeRange(0, totalLen);
      final packet = _decodeGatewayTransportPacket(packetBytes);
      if (packet == null) continue;
      await _handleGatewayPacket(packet);
    }
  }

  Future<void> _handleGatewayPacket(_TransportPacket packet) async {
    final reader = _PacketReader(packet.header);
    switch (packet.type) {
      case _gatewayPacketPeerItem:
        await _handleGatewayPeerItem(
          id: reader.readUint8(),
          flags: reader.readUint8(),
          name: reader.readString8(),
        );
        return;
      case _gatewayPacketPeerDone:
        await _handleGatewayPeerDone(reader.readUint8());
        return;
      case _gatewayPacketSelectPeerResp:
        await _handleGatewaySelectPeerResp(
          id: reader.readUint8(),
          flags: reader.readUint8(),
          name: reader.readString8(),
        );
        return;
      case _gatewayPacketStatus:
        await _handleGatewayStatus(
          flags: reader.readUint8(),
          selectedPeerId: reader.readUint8(),
          name: reader.readString8(),
        );
        return;
    }
  }

  Future<void> _handleGatewayPeerItem({
    required int id,
    required int flags,
    required String name,
  }) async {
    final peer = _GatewayPeer(
      id: id,
      name: name.isEmpty ? "Peer $id" : name,
      attached: (flags & 0x01) != 0,
      keyKnown: (flags & 0x02) != 0,
      selected: (flags & 0x04) != 0,
    );
    _peers.removeWhere((item) => item.id == id);
    _peers.add(peer);
    _peers.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    if (peer.selected) {
      _selectedPeerId = peer.id;
      _selectedPeerName = peer.name;
    }
    if (mounted) setState(() {});
  }

  Future<void> _handleGatewayPeerDone(int count) async {
    final completer = _discoverCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete(List<_GatewayPeer>.from(_peers));
    }
  }

  Future<void> _handleGatewaySelectPeerResp({
    required int id,
    required int flags,
    required String name,
  }) async {
    final peer = _GatewayPeer(
      id: id,
      name: name.isEmpty ? "Peer $id" : name,
      attached: (flags & 0x01) != 0,
      keyKnown: (flags & 0x02) != 0,
      selected: (flags & 0x04) != 0,
    );
    _peers.removeWhere((item) => item.id == id);
    _peers.add(peer);
    _peers.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    if (peer.selected) {
      _selectedPeerId = peer.id;
      _selectedPeerName = peer.name;
    }
    if (mounted) setState(() {});
    final completer = _selectCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete(peer.selected ? peer : null);
    }
  }

  Future<void> _handleGatewayStatus({
    required int flags,
    required int selectedPeerId,
    required String name,
  }) async {
    final hasSelection = (flags & 0x01) != 0;
    _selectedPeerId = hasSelection ? selectedPeerId : null;
    _selectedPeerName = hasSelection
        ? (name.isEmpty ? "Peer $selectedPeerId" : name)
        : null;
    if (mounted) setState(() {});
  }

  Future<List<_GatewayPeer>> _discoverPeers() async {
    await _readyCompleter.future;
    _peers.clear();
    if (mounted) {
      setState(() {
        _isDiscovering = true;
      });
    }
    _discoverCompleter = Completer<List<_GatewayPeer>>();
    await _writeTransportPacket(
      _buildGatewayTransportPacket(type: _gatewayPacketDiscoverReq),
    );

    try {
      return await _discoverCompleter!.future.timeout(const Duration(seconds: 8));
    } on TimeoutException {
      if (!_discoverCompleter!.isCompleted) {
        _discoverCompleter!.complete(List<_GatewayPeer>.from(_peers));
      }
      return List<_GatewayPeer>.from(_peers);
    } finally {
      if (mounted) {
        setState(() {
          _isDiscovering = false;
        });
      }
    }
  }

  Future<_GatewayPeer?> _selectPeer(_GatewayPeer peer) async {
    await _readyCompleter.future;
    _selectCompleter = Completer<_GatewayPeer?>();
    await _writeTransportPacket(
      _buildGatewayTransportPacket(
        type: _gatewayPacketSelectPeerReq,
        header: Uint8List.fromList([peer.id & 0xFF]),
      ),
    );
    try {
      return await _selectCompleter!.future.timeout(const Duration(seconds: 8));
    } on TimeoutException {
      return null;
    }
  }

  Future<void> _discoverAndRefresh() async {
    final peers = await _discoverPeers();
    if (!mounted) return;
    if (peers.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("No Heltec peers found in range")),
      );
    }
  }

  Future<void> _openChat(_GatewayPeer peer) async {
    final selected = await _selectPeer(peer);
    if (!mounted) return;
    if (selected == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Unable to select this peer")),
      );
      return;
    }
    _disconnectOnDispose = false;
    await Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => ChatScreen(
          device: widget.device,
          initialPeerId: selected.id,
          initialPeerName: selected.name,
        ),
      ),
    );
    if (!mounted) return;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final gatewayName = widget.device.platformName.isEmpty
        ? "Heltec Gateway"
        : widget.device.platformName;
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(gatewayName),
            Text(
              _isReady ? "Gateway ready" : "Connecting...",
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(16),
            color: Colors.blueGrey.shade50,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _selectedPeerId == null
                      ? "No Heltec peer selected"
                      : "Current peer: ${_selectedPeerName ?? "Peer $_selectedPeerId"}",
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                Text(
                  _isReady ? "Heltec connected" : "Connecting to Heltec...",
                  style: TextStyle(
                    color: _isReady ? Colors.green.shade700 : Colors.orange.shade700,
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _isReady && !_isDiscovering ? _discoverAndRefresh : null,
                icon: const Icon(Icons.radar),
                label: Text(_isDiscovering ? "Discovering..." : "Discover Heltec Peers"),
              ),
            ),
          ),
          Expanded(
            child: _peers.isEmpty
                ? Center(
                    child: Text(
                      _isDiscovering
                          ? "Searching for nearby Heltec peers..."
                          : "Tap discover to find Heltec peers in LoRa range.",
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    itemCount: _peers.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final peer = _peers[index];
                      final subtitle = peer.attached
                          ? (peer.keyKnown ? "Online now" : "Online, preparing secure chat")
                          : "Found recently";
                      return ListTile(
                        contentPadding: const EdgeInsets.symmetric(vertical: 8),
                        leading: CircleAvatar(
                          child: Text(peer.name.isEmpty ? "?" : peer.name[0].toUpperCase()),
                        ),
                        title: Text(peer.name),
                        subtitle: Text("ID ${peer.id} • $subtitle"),
                        trailing: peer.selected
                            ? const Icon(Icons.check_circle, color: Colors.green)
                            : const Icon(Icons.chevron_right),
                        onTap: () => _openChat(peer),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

// --- CHAT SCREEN ---
class ChatScreen extends StatefulWidget {
  final BluetoothDevice device;
  final int? initialPeerId;
  final String? initialPeerName;
  const ChatScreen({
    required this.device,
    this.initialPeerId,
    this.initialPeerName,
    super.key,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  String get _conversationId {
    final peerId = _selectedPeerId ?? widget.initialPeerId;
    if (peerId == null) {
      return _conversationIdFor(deviceId: widget.device.remoteId.str, peerId: 0);
    }
    return _conversationIdFor(deviceId: widget.device.remoteId.str, peerId: peerId);
  }

  String _conversationIdForPeer(int peerId) {
    return _conversationIdFor(
      deviceId: widget.device.remoteId.str,
      peerId: peerId,
    );
  }

  String get _incomingConversationId {
    final peerId = _activeInboundPeerId ?? _selectedPeerId ?? widget.initialPeerId;
    if (peerId == null) {
      return _conversationIdForPeer(0);
    }
    return _conversationIdForPeer(peerId);
  }

  bool _chunkInFlight = false;
  final Set<String> _earlyChunkAcks = {};
  bool _gatewayMediaReady = true;
  Completer<void>? _gatewayMediaReadyCompleter;
  Future<void> _transportCooldown() async {
  _log("transport cooldown");

  // allow BLE + LoRa buffers to flush
  await Future.delayed(
      const Duration(milliseconds: 180));
}
Future<void> _awaitGatewayMediaReady() async {
  if (targetChar == null) {
    _log("gateway media ready wait skipped: targetChar null");
    return;
  }

  if (_gatewayMediaReady) {
    _gatewayMediaReady = false;
    return;
  }

  final completer = _gatewayMediaReadyCompleter ??= Completer<void>();
  _log("waiting for gateway media ready");
  await completer.future.timeout(const Duration(seconds: 20));
  _gatewayMediaReady = false;
}
void _markGatewayMediaReady({String source = "gateway"}) {
  _gatewayMediaReady = true;
  final completer = _gatewayMediaReadyCompleter;
  if (completer != null && !completer.isCompleted) {
    completer.complete();
  }
  _gatewayMediaReadyCompleter = null;
  _log("gateway media ready source=$source");
}
int _lastImageActivityMs = 0;
void _markImageActivity(String reason) {
  _lastImageActivityMs = DateTime.now().millisecondsSinceEpoch;
  _log("image activity reason=$reason at=$_lastImageActivityMs");
}
Future<void> _audioStabilizationCooldown() async {
  if (_lastImageActivityMs == 0) return;
  const int minGapMs = 900;
  final now = DateTime.now().millisecondsSinceEpoch;
  final elapsed = now - _lastImageActivityMs;
  if (elapsed >= minGapMs) return;

  final waitMs = minGapMs - elapsed;
  _log("audio settle wait=${waitMs}ms after image activity");
  await Future.delayed(Duration(milliseconds: waitMs));
}
Uint8List _silentPcmFrame() {
  // 20ms @ 8kHz mono 16bit
  // 8000 samples/sec → 160 samples / 20ms
  // 160 samples × 2 bytes
  return Uint8List(320);
}
Uint8List _enhanceRecordedTxPcm(Uint8List pcmBytes) {
  if (pcmBytes.length < 2 || pcmBytes.length.isOdd) return pcmBytes;

  final inData = ByteData.sublistView(pcmBytes);
  final outBytes = Uint8List(pcmBytes.length);
  final outData = ByteData.sublistView(outBytes);
  final sampleCount = pcmBytes.length ~/ 2;

  double sumAbs = 0.0;
  double peak = 0.0;

  for (int i = 0; i < sampleCount; i++) {
    final v = inData.getInt16(i * 2, Endian.little).abs().toDouble();
    sumAbs += v;
    if (v > peak) peak = v;
  }

  final avgAbs = sampleCount > 0 ? (sumAbs / sampleCount) : 0.0;
  if (avgAbs < 70.0) return pcmBytes;

  final peakHeadroom = peak > 0 ? (28000.0 / peak) : 1.0;
  double gain = 6800.0 / (avgAbs + 1.0);
  gain = gain.clamp(1.0, 1.55);
  gain = gain.clamp(0.0, peakHeadroom);

  for (int i = 0; i < sampleCount; i++) {
    double v = inData.getInt16(i * 2, Endian.little).toDouble() * gain;

    final av = v.abs();
    if (av > 23500.0) {
      final compressed = 23500.0 + ((av - 23500.0) / 6.0);
      v = v.isNegative ? -compressed : compressed;
    }

    if (v > 32767) v = 32767;
    if (v < -32768) v = -32768;
    outData.setInt16(i * 2, v.round(), Endian.little);
  }

  return outBytes;
}
Uint8List _polishRecordedRxPcm(Uint8List pcmBytes) {
  if (pcmBytes.length < 2 || pcmBytes.length.isOdd) return pcmBytes;

  final inData = ByteData.sublistView(pcmBytes);
  final outBytes = Uint8List(pcmBytes.length);
  final outData = ByteData.sublistView(outBytes);
  final sampleCount = pcmBytes.length ~/ 2;

  for (int i = 0; i < sampleCount; i++) {
    double v = inData.getInt16(i * 2, Endian.little).toDouble() * 1.12;

    final av = v.abs();
    if (av > 24000.0) {
      final limited = 24000.0 + ((av - 24000.0) / 6.0);
      v = v.isNegative ? -limited : limited;
    }

    if (v > 32767) v = 32767;
    if (v < -32768) v = -32768;
    outData.setInt16(i * 2, v.round(), Endian.little);
  }

  return outBytes;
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

  static const int _maxAllowedPackets = 80;
  static const int _loraPayloadBytes = 80; // conservative chunk size for noisy links
  static const int _bleBatchBytes = 200;
  static const int _imageChunkSizeBytes = 140;
  static const int _transportMagicLo = 0xB5;
  static const int _transportMagicHi = 0x62;
  static const int _transportVersion = 1;
  static const int _transportPrefixBytes = 11;
  static const int _packetTextMsg = 1;
  static const int _packetTextAck = 2;
  static const int _packetTextCnak = 3;
  static const int _packetTextStart = 31;
  static const int _packetTextChunk = 32;
  static const int _packetTextDone = 33;
  static const int _packetImageStart = 4;
  static const int _packetImageChunk = 5;
  static const int _packetImageDone = 6;
  static const int _packetImageCack = 7;
  static const int _packetImageCnak = 8;
  static const int _packetImageDack = 9;
  static const int _packetAudioChunk = 10;
  static const int _packetAudioDone = 11;
  static const int _packetAudioCack = 12;
  static const int _packetAudioCnak = 13;
  static const int _packetAudioDack = 14;
  static const int _packetImageCnakBatch = 15;
  static const int _packetAudioCnakBatch = 16;
  static const int _packetRtStart = 15;
  static const int _packetRtAudio = 16;
  static const int _packetRtStop = 17;
  static const int _packetGatewayDiscoverReq = 18;
  static const int _packetGatewayPeerItem = 19;
  static const int _packetGatewayPeerDone = 20;
  static const int _packetGatewaySelectPeerReq = 21;
  static const int _packetGatewaySelectPeerResp = 22;
  static const int _packetGatewayStatus = 23;
  static const int _packetGatewayMediaReady = 24;
  static const int _packetGatewayInboundPeer = 25;
  static const int _textChunkSizeBytes = 160;
  
  void _log(String message) {
    debugPrint("[$_logTag] $message");
  }
  String _notificationTitle() {
    final name = widget.device.platformName.trim();
    return name.isEmpty ? "Heltec Chat" : name;
  }
  Future<void> _notifyIncoming(String body) async {
    await NotificationService.instance.showMessage(
      title: _notificationTitle(),
      body: body,
    );
  }

  Future<void> _handleInboundPeerPacket({
    required int sourcePeerId,
    required Uint8List payload,
  }) async {
    final innerPacket = _decodeTransportPacket(payload);
    if (innerPacket == null) {
      _log("inbound peer wrapper decode failed source=$sourcePeerId bytes=${payload.length}");
      return;
    }

    final previousPeerId = _activeInboundPeerId;
    _activeInboundPeerId = sourcePeerId;
    _log(
      "inbound peer packet source=$sourcePeerId "
      "innerType=${innerPacket.type} bytes=${payload.length} "
      "conversation=$_incomingConversationId",
    );
    try {
      await _dispatchTransportPacket(innerPacket);
    } finally {
      _activeInboundPeerId = previousPeerId;
    }
  }
  int _crc32(List<int> bytes) {
    const int polynomial = 0xEDB88320;
    int crc = 0xFFFFFFFF;
    for (final b in bytes) {
      crc ^= (b & 0xFF);
      for (int i = 0; i < 8; i++) {
        if ((crc & 1) != 0) {
          crc = (crc >> 1) ^ polynomial;
        } else {
          crc = crc >> 1;
        }
      }
    }
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }
  int _crc32OfString(String value) {
    return _crc32(utf8.encode(value));
  }
  Uint8List _u16Bytes(int value) =>
      Uint8List.fromList([value & 0xFF, (value >> 8) & 0xFF]);
  Uint8List _u32Bytes(int value) => Uint8List.fromList([
        value & 0xFF,
        (value >> 8) & 0xFF,
        (value >> 16) & 0xFF,
        (value >> 24) & 0xFF,
      ]);
  Uint8List _u64Bytes(int value) {
    final out = Uint8List(8);
    for (int i = 0; i < 8; i++) {
      out[i] = (value >> (8 * i)) & 0xFF;
    }
    return out;
  }

  Uint8List _string8(String value) {
    final bytes = utf8.encode(value);
    if (bytes.length > 255) {
      throw ArgumentError("string too long for transport header");
    }
    return Uint8List.fromList([bytes.length, ...bytes]);
  }
  List<int> _readUint16List(Uint8List bytes) {
    if (bytes.length.isOdd) return const [];
    final values = <int>[];
    for (int offset = 0; offset < bytes.length; offset += 2) {
      values.add(bytes[offset] | (bytes[offset + 1] << 8));
    }
    return values;
  }
  Uint8List _u16ListBytes(List<int> values) {
    final out = BytesBuilder(copy: false);
    for (final value in values) {
      out.add(_u16Bytes(value));
    }
    return out.takeBytes();
  }

  Uint8List _buildTransportPacket({
    required int type,
    Uint8List? header,
    Uint8List? payload,
  }) {
    final headerBytes = header ?? Uint8List(0);
    final payloadBytes = payload ?? Uint8List(0);
    if (headerBytes.length > 255) {
      throw ArgumentError("transport header too large");
    }
    if (payloadBytes.length > 0xFFFF) {
      throw ArgumentError("transport payload too large");
    }

    final crcInput = BytesBuilder(copy: false)
      ..add([
        _transportVersion,
        type,
        headerBytes.length,
        payloadBytes.length & 0xFF,
        (payloadBytes.length >> 8) & 0xFF,
      ])
      ..add(headerBytes)
      ..add(payloadBytes);
    final crc = _crc32(crcInput.takeBytes());

    return Uint8List.fromList([
      _transportMagicLo,
      _transportMagicHi,
      _transportVersion,
      type,
      headerBytes.length,
      payloadBytes.length & 0xFF,
      (payloadBytes.length >> 8) & 0xFF,
      crc & 0xFF,
      (crc >> 8) & 0xFF,
      (crc >> 16) & 0xFF,
      (crc >> 24) & 0xFF,
      ...headerBytes,
      ...payloadBytes,
    ]);
  }

  _TransportPacket? _decodeTransportPacket(Uint8List packetBytes) {
    if (packetBytes.length < _transportPrefixBytes) return null;
    if (packetBytes[0] != _transportMagicLo || packetBytes[1] != _transportMagicHi) {
      return null;
    }

    final version = packetBytes[2];
    final type = packetBytes[3];
    final headerLen = packetBytes[4];
    final payloadLen = packetBytes[5] | (packetBytes[6] << 8);
    final expectedTotal = _transportPrefixBytes + headerLen + payloadLen;
    if (version != _transportVersion || packetBytes.length != expectedTotal) {
      return null;
    }

    final expectedCrc = packetBytes[7] |
        (packetBytes[8] << 8) |
        (packetBytes[9] << 16) |
        (packetBytes[10] << 24);
    final crcInput = BytesBuilder(copy: false)
      ..add(packetBytes.sublist(2, 7))
      ..add(packetBytes.sublist(_transportPrefixBytes, _transportPrefixBytes + headerLen))
      ..add(packetBytes.sublist(_transportPrefixBytes + headerLen, expectedTotal));
    final actualCrc = _crc32(crcInput.takeBytes());
    if (actualCrc != expectedCrc) {
      _log("transport crc mismatch type=$type expected=$expectedCrc actual=$actualCrc");
      return null;
    }

    final headerStart = _transportPrefixBytes;
    final payloadStart = headerStart + headerLen;
    return _TransportPacket(
      type: type,
      header: Uint8List.sublistView(packetBytes, headerStart, payloadStart),
      payload: Uint8List.sublistView(packetBytes, payloadStart, expectedTotal),
    );
  }

  Future<void> _writeTransportPacket(Uint8List packet) async {
    _writeQueue = _writeQueue.then((_) async {
      if (targetChar == null) {
        _log("writeTransportPacket skipped: targetChar null");
        return;
      }
      final packetType = packet.length >= 4 ? packet[3] : -1;
      final charUuid = targetChar!.uuid.toString();
      final deviceId = widget.device.remoteId.str;
      _log(
          "tx packet start device=$deviceId char=$charUuid type=$packetType bytes=${packet.length}");
      int offset = 0;
      int batchIndex = 0;
      while (offset < packet.length) {
        final end = (offset + _bleBatchBytes > packet.length)
            ? packet.length
            : offset + _bleBatchBytes;
        final chunk = Uint8List.sublistView(packet, offset, end);
        _log(
            "tx ble batch start index=$batchIndex device=$deviceId char=$charUuid bytes=${chunk.length}");
        await targetChar!.write(chunk, withoutResponse: false);
        _log(
            "tx ble batch success index=$batchIndex device=$deviceId char=$charUuid bytes=${chunk.length}");
        offset = end;
        batchIndex++;
      }
      _log(
          "tx packet success device=$deviceId char=$charUuid type=$packetType bytes=${packet.length}");
    }).catchError((e) {
      _log("writeTransportPacket error: $e");
    });
    await _writeQueue;
  }
  Future<void> _writeMediaTransportPacket(Uint8List packet) async {
    await _awaitGatewayMediaReady();
    await _writeTransportPacket(packet);
  }
  void _clearAckStateForId(String id) {
    _earlyChunkAcks.removeWhere((k) => k.startsWith("$id:"));
    _chunkAckWaiters.removeWhere((k, _) => k.startsWith("$id:"));
  }
  Future<void> _sendTextWithCrc({
    required String id,
    required int timestamp,
    required String text,
  }) async {
    final textBytes = Uint8List.fromList(utf8.encode(text));
    if (textBytes.length > _textChunkSizeBytes) {
      await _sendChunkedText(
        id: id,
        timestamp: timestamp,
        text: text,
        textBytes: textBytes,
      );
      return;
    }
    final crc = _crc32OfString(text);
    _textTxCache[id] = _TextTxCacheEntry(
      timestamp: timestamp,
      text: text,
      crc: crc,
    );
    final header = BytesBuilder(copy: false)
      ..add(_string8(id))
      ..add(_u64Bytes(timestamp))
      ..add(_u32Bytes(crc));
    await _writeTransportPacket(
      _buildTransportPacket(
        type: _packetTextMsg,
        header: header.takeBytes(),
        payload: Uint8List.fromList(utf8.encode(text)),
      ),
    );
  }
  Future<void> _sendChunkedText({
    required String id,
    required int timestamp,
    required String text,
    required Uint8List textBytes,
  }) async {
    final crc = _crc32(textBytes);
    _textTxCache[id] = _TextTxCacheEntry(
      timestamp: timestamp,
      text: text,
      crc: crc,
    );

    final chunks = <Uint8List>[];
    for (int i = 0; i < textBytes.length; i += _textChunkSizeBytes) {
      final end = (i + _textChunkSizeBytes > textBytes.length)
          ? textBytes.length
          : i + _textChunkSizeBytes;
      chunks.add(Uint8List.sublistView(textBytes, i, end));
    }
    final total = chunks.length;

    final startHeader = BytesBuilder(copy: false)
      ..add(_string8(id))
      ..add(_u64Bytes(timestamp))
      ..add(_u16Bytes(total));
    await _writeTransportPacket(
      _buildTransportPacket(
        type: _packetTextStart,
        header: startHeader.takeBytes(),
      ),
    );

    for (int i = 0; i < total; i++) {
      final chunk = chunks[i];
      final chunkHeader = BytesBuilder(copy: false)
        ..add(_string8(id))
        ..add(_u16Bytes(i))
        ..add(_u16Bytes(total))
        ..add(_u32Bytes(_crc32(chunk)));
      await _writeTransportPacket(
        _buildTransportPacket(
          type: _packetTextChunk,
          header: chunkHeader.takeBytes(),
          payload: chunk,
        ),
      );
    }

    final doneHeader = BytesBuilder(copy: false)
      ..add(_string8(id))
      ..add(_u64Bytes(timestamp))
      ..add(_u16Bytes(total))
      ..add(_u32Bytes(crc));
    await _writeTransportPacket(
      _buildTransportPacket(
        type: _packetTextDone,
        header: doneHeader.takeBytes(),
      ),
    );
  }
  int _estimatePacketCount(int byteLength) {
    if (byteLength <= 0) return 0;
    return (byteLength / _imageChunkSizeBytes).ceil();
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
    _incomingPacketBuffer.clear();
    _log("ptt buffers cleared reason=$reason");
  }
  Future<void> _resetMedia() async {

  _log("RESET MEDIA");

  try {

    // stop recorder if running
    if (await _audioRecorder.isRecording()) {
      await _audioRecorder.stop();
    }

      } catch (_) {}

      _recordStopTimer?.cancel();

      _isRecordingAudio = false;
      _incomingPacketBuffer.clear();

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
  img.Image _resizeImageToMax(img.Image source, int maxDimension) {
    final w = source.width;
    final h = source.height;
    if (w <= maxDimension && h <= maxDimension) return source;

    int newW;
    int newH;
    if (w > h) {
      newW = maxDimension;
      newH = (h * maxDimension / w).round();
    } else {
      newH = maxDimension;
      newW = (w * maxDimension / h).round();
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
  Future<void> _dispatchTransportPacket(_TransportPacket packet) async {
    final reader = _PacketReader(packet.header);

    switch (packet.type) {
      case _packetTextMsg:
        final id = reader.readString8();
        final timestamp = reader.readUint64();
        final crc = reader.readUint32();
        final text = utf8.decode(packet.payload, allowMalformed: true);
        await _handleTextPipe("MSG|$id|$timestamp|$crc|$text");
        return;
      case _packetTextStart:
        await _handleTextStartBinary(
          id: reader.readString8(),
          timestamp: reader.readUint64(),
          total: reader.readUint16(),
        );
        return;
      case _packetTextChunk:
        await _handleTextChunkBinary(
          id: reader.readString8(),
          seq: reader.readUint16(),
          total: reader.readUint16(),
          expectedCrc: reader.readUint32(),
          payload: packet.payload,
        );
        return;
      case _packetTextDone:
        await _handleTextDoneBinary(
          id: reader.readString8(),
          timestamp: reader.readUint64(),
          total: reader.readUint16(),
          expectedCrc: reader.readUint32(),
        );
        return;
      case _packetTextAck:
        await _handleTextPipe("ACK|${reader.readString8()}");
        return;
      case _packetTextCnak:
        await _handleTextPipe("CNAK|${reader.readString8()}");
        return;
      case _packetImageStart:
        await _handleImageStartBinary(
          id: reader.readString8(),
          total: reader.readUint16(),
          extension: reader.readString8(),
        );
        return;
      case _packetImageChunk:
        await _handleImageChunkBinary(
          id: reader.readString8(),
          seq: reader.readUint16(),
          total: reader.readUint16(),
          expectedCrc: reader.readUint32(),
          payload: packet.payload,
        );
        return;
      case _packetImageDone:
        await _handleImageDoneBinary(
          id: reader.readString8(),
          total: reader.readUint16(),
          expectedCrc: reader.readUint32(),
        );
        return;
      case _packetImageCack:
        await _handleImageAckBinary(
          id: reader.readString8(),
          seq: reader.readUint16(),
        );
        return;
      case _packetImageCnak:
        await _handleImageCnakBinary(
          id: reader.readString8(),
          seq: reader.readUint16(),
        );
        return;
      case _packetImageCnakBatch:
        await _handleImageCnakBatchBinary(
          id: reader.readString8(),
          seqs: _readUint16List(packet.payload),
        );
        return;
      case _packetImageDack:
        await _handleImageDackBinary(reader.readString8());
        return;
      case _packetAudioChunk:
        final id = reader.readString8();
        final seq = reader.readUint16();
        final total = reader.readUint16();
        final crc = reader.readUint32();
        await _handleAudioPipe(
          "CHUNK|$id|$seq|$total|$crc|${base64Encode(packet.payload)}",
        );
        return;
      case _packetAudioDone:
        final id = reader.readString8();
        final total = reader.readUint16();
        final crc = reader.readUint32();
        await _handleAudioPipe("DONE|$id|$total|$crc");
        return;
      case _packetAudioCack:
        await _handleAudioPipe(
          "CACK|${reader.readString8()}|${reader.readUint16()}",
        );
        return;
      case _packetAudioCnak:
        await _handleAudioPipe(
          "CNAK|${reader.readString8()}|${reader.readUint16()}",
        );
        return;
      case _packetAudioCnakBatch:
        await _handleAudioCnakBatchBinary(
          id: reader.readString8(),
          seqs: _readUint16List(packet.payload),
        );
        return;
      case _packetAudioDack:
        await _handleAudioPipe("DACK|${reader.readString8()}");
        return;
      case _packetGatewayPeerItem:
        await _handleGatewayPeerItem(
          id: reader.readUint8(),
          flags: reader.readUint8(),
          name: reader.readString8(),
        );
        return;
      case _packetGatewayPeerDone:
        await _handleGatewayPeerDone(reader.readUint8());
        return;
      case _packetGatewaySelectPeerResp:
        await _handleGatewaySelectPeerResp(
          id: reader.readUint8(),
          flags: reader.readUint8(),
          name: reader.readString8(),
        );
        return;
      case _packetGatewayStatus:
        await _handleGatewayStatus(
          flags: reader.readUint8(),
          selectedPeerId: reader.readUint8(),
          name: reader.readString8(),
        );
        return;
      case _packetGatewayMediaReady:
        _markGatewayMediaReady();
        return;
      case _packetGatewayInboundPeer:
        await _handleInboundPeerPacket(
          sourcePeerId: reader.readUint8(),
          payload: packet.payload,
        );
        return;
      default:
        _log("unknown transport packet type=${packet.type}");
    }
  }
  Future<void> _handleTextPipe(String line) async {
    final parts = line.split("|");
    if (parts.isEmpty) return;

    final type = parts[0];

    if (type == "MSG") {
      if (parts.length < 4) return;

      final id = parts[1];
      final ts = int.tryParse(parts[2]);
      if (id.isEmpty || ts == null) return;

      int? expectedCrc;
      late final String text;
      if (parts.length >= 5) {
        final crcCandidate = int.tryParse(parts[3]);
        if (crcCandidate != null) {
          expectedCrc = crcCandidate;
          text = parts.sublist(4).join("|");
        } else {
          text = parts.sublist(3).join("|");
        }
      } else {
        text = parts.sublist(3).join("|");
      }

      if (expectedCrc != null) {
        final actualCrc = _crc32OfString(text);
        if (actualCrc != expectedCrc) {
          _log("text crc mismatch id=$id expected=$expectedCrc actual=$actualCrc");
          await _writeRawLine("T|CNAK|$id");
          return;
        }
      }

      final exists = await DatabaseService.messageExists(id);

      if (!exists) {
        await DatabaseService.insertMessage({
          "id": id,
          "text": text,
          "timestamp": ts,
          "status": "delivered",
          "fromUser": "REMOTE",
          "conversationId": _incomingConversationId,
        });
        await _notifyIncoming("Text message received");
      }

      _log("text recv ack send id=$id convo=$_incomingConversationId");
      await _writeRawLine("T|ACK|$id");
      _loadMessagesFromDB();
    } else if (type == "ACK") {
      if (parts.length < 2) return;
      final id = parts[1];
      _textTxCache.remove(id);
      await DatabaseService.updateStatus(id, "delivered");
      _log("text ack matched id=$id");
      _loadMessagesFromDB();
    } else if (type == "CACK") {
      _log("text pipe ignoring CACK");
    } else if (type == "DACK") {
      if (parts.length < 2) return;
      final id = parts[1];
      _doneAckWaiters.remove(id);
      _log("text dack cleanup id=$id");
    } else if (type == "CNAK") {
      if (parts.length < 2) return;
      final id = parts[1];
      final entry = _textTxCache[id];
      if (entry == null) {
        _log("text cnak no-cache id=$id");
        return;
      }
      await _sendTextWithCrc(
        id: id,
        timestamp: entry.timestamp,
        text: entry.text,
      );
      _log("text cnak resend id=$id");
    }
  }
  void _clearTextAssembly(String id) {
    _textBuffer.remove(id);
    _textTotal.remove(id);
    _textTimestamp.remove(id);
  }

  Future<void> _handleTextStartBinary({
    required String id,
    required int timestamp,
    required int total,
  }) async {
    if (id.isEmpty || total <= 0) return;
    _textBuffer[id] = List<Uint8List>.generate(total, (_) => Uint8List(0));
    _textTotal[id] = total;
    _textTimestamp[id] = timestamp;
    _log("text start received id=$id total=$total");
  }

  Future<void> _handleTextChunkBinary({
    required String id,
    required int seq,
    required int total,
    required int expectedCrc,
    required Uint8List payload,
  }) async {
    if (id.isEmpty || total <= 0 || seq < 0 || seq >= total) return;

    final actualCrc = _crc32(payload);
    if (actualCrc != expectedCrc) {
      _log("text chunk crc mismatch id=$id seq=$seq expected=$expectedCrc actual=$actualCrc");
      await _writeRawLine("T|CNAK|$id");
      _clearTextAssembly(id);
      return;
    }

    final buffer =
        _textBuffer.putIfAbsent(id, () => List<Uint8List>.generate(total, (_) => Uint8List(0)));
    if (buffer.length != total) {
      _textBuffer[id] = List<Uint8List>.generate(total, (_) => Uint8List(0));
    }
    _textTotal[id] = total;

    final target = _textBuffer[id]!;
    if (target[seq].isEmpty) {
      target[seq] = Uint8List.fromList(payload);
    }
  }

  Future<void> _handleTextDoneBinary({
    required String id,
    required int timestamp,
    required int total,
    required int expectedCrc,
  }) async {
    if (id.isEmpty || total <= 0) return;

    final exists = await DatabaseService.messageExists(id);
    if (exists) {
      _log("text done duplicate ack send id=$id convo=$_incomingConversationId");
      await _writeRawLine("T|ACK|$id");
      _clearTextAssembly(id);
      return;
    }

    final buffer = _textBuffer[id];
    if (buffer == null || buffer.length != total || buffer.any((chunk) => chunk.isEmpty)) {
      _log("text done missing chunks id=$id total=$total have=${buffer?.length ?? 0}");
      await _writeRawLine("T|CNAK|$id");
      _clearTextAssembly(id);
      return;
    }

    final bytes = BytesBuilder(copy: false);
    for (final chunk in buffer) {
      bytes.add(chunk);
    }
    final fullBytes = bytes.takeBytes();
    final actualCrc = _crc32(fullBytes);
    if (actualCrc != expectedCrc) {
      _log("text done crc mismatch id=$id expected=$expectedCrc actual=$actualCrc");
      await _writeRawLine("T|CNAK|$id");
      _clearTextAssembly(id);
      return;
    }

    final text = utf8.decode(fullBytes, allowMalformed: true);
    await DatabaseService.insertMessage({
      "id": id,
      "text": text,
      "timestamp": _textTimestamp[id] ?? timestamp,
      "status": "delivered",
      "fromUser": "REMOTE",
      "conversationId": _incomingConversationId,
    });
    await _notifyIncoming("Text message received");
    _log("text done ack send id=$id convo=$_incomingConversationId");
    await _writeRawLine("T|ACK|$id");
    _clearTextAssembly(id);
    _loadMessagesFromDB();
  }
  Future<void> _handleGatewayPeerItem({
    required int id,
    required int flags,
    required String name,
  }) async {
    final peer = _GatewayPeer(
      id: id,
      name: name.isEmpty ? "Peer $id" : name,
      attached: (flags & 0x01) != 0,
      keyKnown: (flags & 0x02) != 0,
      selected: (flags & 0x04) != 0,
    );
    _gatewayPeers.removeWhere((p) => p.id == id);
    _gatewayPeers.add(peer);
    _gatewayPeers.sort((a, b) => a.id.compareTo(b.id));
    if (peer.selected) {
      _selectedPeerId = peer.id;
      _selectedPeerName = peer.name;
    }
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _handleGatewayPeerDone(int count) async {
    _log("gateway peer list done count=$count");
    final completer = _discoverPeersCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete(List<_GatewayPeer>.from(_gatewayPeers));
    }
  }

  Future<void> _handleGatewaySelectPeerResp({
    required int id,
    required int flags,
    required String name,
  }) async {
    final peer = _GatewayPeer(
      id: id,
      name: name.isEmpty ? "Peer $id" : name,
      attached: (flags & 0x01) != 0,
      keyKnown: (flags & 0x02) != 0,
      selected: (flags & 0x04) != 0,
    );
    if (peer.selected) {
      _selectedPeerId = peer.id;
      _selectedPeerName = peer.name;
    }
    _gatewayPeers.removeWhere((p) => p.id == id);
    _gatewayPeers.add(peer);
    if (mounted) {
      setState(() {});
    }
    final completer = _selectPeerCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete(peer.selected ? peer : null);
    }
  }

  Future<void> _handleGatewayStatus({
    required int flags,
    required int selectedPeerId,
    required String name,
  }) async {
    final hasSelection = (flags & 0x01) != 0;
    _selectedPeerId = hasSelection && selectedPeerId > 0 ? selectedPeerId : null;
    _selectedPeerName = hasSelection
        ? (name.isEmpty ? "Peer $selectedPeerId" : name)
        : null;
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _sendGatewayDiscoverRequest() async {
    _gatewayPeers.clear();
    _discoverPeersCompleter = Completer<List<_GatewayPeer>>();
    await _writeTransportPacket(
      _buildTransportPacket(type: _packetGatewayDiscoverReq),
    );
  }

  Future<List<_GatewayPeer>> _discoverGatewayPeers() async {
    await _sendGatewayDiscoverRequest();
    final completer = _discoverPeersCompleter!;
    try {
      return await completer.future.timeout(const Duration(seconds: 8));
    } on TimeoutException {
      _log("gateway peer discovery timeout");
      if (!completer.isCompleted) {
        completer.complete(List<_GatewayPeer>.from(_gatewayPeers));
      }
      return List<_GatewayPeer>.from(_gatewayPeers);
    }
  }

  Future<_GatewayPeer?> _selectGatewayPeer(int id) async {
    _selectPeerCompleter = Completer<_GatewayPeer?>();
    await _writeTransportPacket(
      _buildTransportPacket(
        type: _packetGatewaySelectPeerReq,
        header: Uint8List.fromList([id & 0xFF]),
      ),
    );
    try {
      return await _selectPeerCompleter!.future.timeout(const Duration(seconds: 8));
    } on TimeoutException {
      _log("gateway peer select timeout id=$id");
      return null;
    }
  }

  Future<bool> _ensurePeerSelected() async {
    if (_selectedPeerId != null) {
      return true;
    }
    if (!mounted) return false;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text("Select a Heltec peer first")),
    );
    return false;
  }

  Future<void> _openPeerPicker() async {
    final peers = await _discoverGatewayPeers();
    if (!mounted) return;
    if (peers.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("No attached Heltec peers found")),
      );
      return;
    }

    final selected = await showModalBottomSheet<_GatewayPeer>(
      context: context,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: peers
              .map(
                (peer) => ListTile(
                  leading: Icon(
                    peer.selected ? Icons.chat_bubble : Icons.router,
                  ),
                  title: Text(peer.name),
                  subtitle: Text(
                    "ID ${peer.id} • ${peer.attached ? "attached" : "offline"} • ${peer.keyKnown ? "key cached" : "key fetch needed"}",
                  ),
                  onTap: () => Navigator.pop(context, peer),
                ),
              )
              .toList(),
        ),
      ),
    );

    if (selected == null) return;
    final peer = await _selectGatewayPeer(selected.id);
    if (!mounted) return;
    if (peer == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Peer selection failed")),
      );
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text("Chat peer set to ${peer.name}")),
    );
    _loadMessagesFromDB();
  }
Future<void> _handleAudioPipe(String line) async {

  final parts = line.split("|");
  if (parts.isEmpty) return;

  final type = parts[0];

  if (type == "CHUNK") {
    if (parts.length < 5) return;

    final id = parts[1];
    final seq = int.tryParse(parts[2]);
    final total = int.tryParse(parts[3]);
    if (id.isEmpty || seq == null || total == null || seq < 0 || total <= 0 || seq >= total) {
      return;
    }

    // On noisy links, corrupted/truncated lines appear often.
    // Do not CNAK immediately here; DONE stage requests only truly missing chunks.
    if (parts.length < 6) {
      _log("audio chunk malformed drop id=$id seq=$seq parts=${parts.length}");
      return;
    }

    int? expectedCrc;
    late final String payload;
    final crcCandidate = int.tryParse(parts[4]);
    if (crcCandidate != null) {
      expectedCrc = crcCandidate;
      payload = parts.sublist(5).join("|");
    } else {
      _log("audio chunk invalid crc header drop id=$id seq=$seq");
      return;
    }

    List<int> decoded;
    try {
      decoded = base64Decode(payload);
    } catch (_) {
      _log("audio chunk base64 decode failed drop id=$id seq=$seq");
      return;
    }

    if (expectedCrc != null) {
      final actualCrc = _crc32(decoded);
      if (actualCrc != expectedCrc) {
        _log("audio chunk crc mismatch id=$id seq=$seq expected=$expectedCrc actual=$actualCrc");
        return;
      }
    }

    final alreadySaved = await DatabaseService.messageExists(id);
    if (alreadySaved) {
      _log("audio duplicate chunk already saved id=$id seq=$seq");
      await _writeRawLine("A|DACK|$id");
      _audioPendingDoneCrc.remove(id);
      return;
    }

    _audioLastSeenMs[id] = DateTime.now().millisecondsSinceEpoch;
    audioBuffer.putIfAbsent(id, () => List.generate(total, (_) => []));
    if (audioBuffer[id]!.length != total) {
      audioBuffer[id] = List.generate(total, (_) => []);
    }
    audioTotal[id] = total;

    if (audioBuffer[id]![seq].isEmpty) {
      audioBuffer[id]![seq] = decoded;
    }

    await _tryFinalizePendingAudio(id);
  }

  else if (type == "DONE") {
    if (parts.length < 2) return;

    final id = parts[1];
    final alreadySaved = await DatabaseService.messageExists(id);
    if (alreadySaved) {
      _log("audio duplicate done already saved id=$id");
      await _writeRawLine("A|DACK|$id");
      _audioPendingDoneCrc.remove(id);
      return;
    }
    if (!audioBuffer.containsKey(id)) return;

    final total = parts.length >= 3 ? int.tryParse(parts[2]) : null;
    final expectedCrc = parts.length >= 4 ? int.tryParse(parts[3]) : null;
    if (total != null && total > 0) {
      audioTotal[id] = total;
    }
    if (expectedCrc != null) {
      _audioPendingDoneCrc[id] = expectedCrc;
    }

    if (total != null && total > 0 && audioBuffer[id]!.length != total) {
      final missing = <int>[];
      for (int i = 0; i < total; i++) {
        if (i >= audioBuffer[id]!.length || audioBuffer[id]![i].isEmpty) {
          missing.add(i);
        }
      }
      _log("audio done total mismatch id=$id total=$total have=${audioBuffer[id]!.length}");
      return;
    }

    if (audioBuffer[id]!.any((c) => c.isEmpty)) {
      final missing = <int>[];
      for (int i = 0; i < audioBuffer[id]!.length; i++) {
        if (audioBuffer[id]![i].isEmpty) {
          missing.add(i);
        }
      }
      _log("audio done but chunks missing id=$id");
      return;
    }

    final full = <int>[];
    for (final p in audioBuffer[id]!) {
      full.addAll(p);
    }

    if (expectedCrc != null) {
      final actualCrc = _crc32(full);
      if (actualCrc != expectedCrc) {
        _log("audio done crc mismatch id=$id expected=$expectedCrc actual=$actualCrc");
        return;
      }
    }

    await _tryFinalizePendingAudio(id);
  }

  else if (type == "CACK") {
    _log("audio app cack ignored");
  }

  else if (type == "DACK") {
    if (parts.length < 2) return;
    final id = parts[1];

    final waiter = _doneAckWaiters[id];
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
      _log("dack matched id=$id");
    }

  }

  else if (type == "CNAK") {
    _log("audio app cnak ignored");
  }

  else if (type == "ACK") {
    if (parts.length < 2) return;
    final id = parts[1];
    await DatabaseService.updateStatus(id, "delivered");
    _loadMessagesFromDB();
  }
}
  Future<void> _handleAudioCnakBatchBinary({
    required String id,
    required List<int> seqs,
  }) async {
    _log("audio app cnak batch ignored id=$id count=${seqs.length}");
  }
  Future<void> _tryFinalizePendingAudio(String id) async {
    final expectedCrc = _audioPendingDoneCrc[id];
    final total = audioTotal[id];
    final chunks = audioBuffer[id];
    if (expectedCrc == null || total == null || chunks == null) return;
    if (chunks.length != total || chunks.any((chunk) => chunk.isEmpty)) return;

    final full = <int>[];
    for (final chunk in chunks) {
      full.addAll(chunk);
    }

    final actualCrc = _crc32(full);
    if (actualCrc != expectedCrc) {
      _log("audio finalize crc mismatch id=$id expected=$expectedCrc actual=$actualCrc");
      return;
    }

    final pcm = await _codec2Decode(Uint8List.fromList(full));
    final polishedPcm = _polishRecordedRxPcm(pcm);
    final wav = _buildWavFromPcm(polishedPcm);

    final dir = await getApplicationDocumentsDirectory();
    final file = File("${dir.path}/$id.wav");
    await file.writeAsBytes(wav);
    _log("audio finalize dack send id=$id convo=$_incomingConversationId");
    await _writeRawLine("A|DACK|$id");

    final exists = await DatabaseService.messageExists(id);
    if (!exists) {
      await DatabaseService.insertMessage({
        "id": id,
        "text": file.path,
        "timestamp": DateTime.now().millisecondsSinceEpoch,
        "status": "delivered",
        "fromUser": "REMOTE",
        "isImage": 2,
        "conversationId": _incomingConversationId,
      });
      await _notifyIncoming("Audio message received");
    }

    _audioPendingDoneCrc.remove(id);
    audioBuffer.remove(id);
    audioTotal.remove(id);
    _loadMessagesFromDB();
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
  Future<Uint8List> _compressToTargetAvifWithLimit(
    img.Image source, {
    required int targetSizeKb,
  }) async {
    int low = _minQuality;
    int high = _maxQuality;

    final inputBytes = Uint8List.fromList(img.encodePng(source));
    Uint8List bestBytes = await _encodeAvifWithQuality(inputBytes, _minQuality);
    while (low <= high) {
      final mid = (low + high) ~/ 2;
      final bytes = await _encodeAvifWithQuality(inputBytes, mid);
      final sizeKb = bytes.length / 1024.0;

      if (sizeKb <= targetSizeKb) {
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
  Future<Uint8List> _whatsappStyleOptimizeBytesAdaptive(
    Uint8List bytes, {
    required int maxDimension,
    required int targetSizeKb,
  }) async {
    final decoded = await _decodeAnyToImage(bytes);
    if (decoded == null) return Uint8List(0);

    final resized = _resizeImageToMax(decoded, maxDimension);
    final denoised = _denoiseImage(resized);
    return _compressToTargetAvifWithLimit(
      denoised,
      targetSizeKb: targetSizeKb,
    );
  }

  Future<_CompressedImageResult> _compressSenderImage({
    required File file,
    required int maxDimension,
    required int targetSizeKb,
  }) async {
    try {
      final whatsappBytes = await _whatsappStyleOptimizeBytesAdaptive(
        await file.readAsBytes(),
        maxDimension: maxDimension,
        targetSizeKb: targetSizeKb,
      );
      if (whatsappBytes.isNotEmpty) {
        _log("sender whatsapp-style compression success bytes=${whatsappBytes.length}");
        return _CompressedImageResult(bytes: whatsappBytes, extension: "avif");
      }
    } catch (e) {
      _log("sender whatsapp-style compression failed: $e");
    }

    _log("sender compression fallback to cv2");
    try {
      final nativeCompressed = await _codec2Channel.invokeMethod<Map<dynamic, dynamic>>(
        "compressImageCv2",
        {
          "path": file.path,
          "maxDimension": maxDimension,
          "targetSizeKb": targetSizeKb,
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
      _log("sender cv2 fallback compression failed: $e");
    }

    return _CompressedImageResult(bytes: Uint8List(0), extension: "avif");
  }

  BluetoothCharacteristic? targetChar;
  static const MethodChannel _codec2Channel =
      MethodChannel("com.example.lora_voice_app/codec2");

  final TextEditingController controller = TextEditingController();
  final List<Widget> chatMessages = [];
  final ScrollController _scrollController = ScrollController();
  Map<String, List<List<int>>> audioBuffer = {};
  final Map<String, List<Uint8List>> _textBuffer = {};
  final Map<String, int> _textTotal = {};
  final Map<String, int> _textTimestamp = {};
  Map<String, int> audioTotal = {};
  final Map<String, List<Uint8List>> _imageBuffer = {};
  final Map<String, int> _imageTotal = {};
  final Map<String, String> _imageExtension = {};
  String? _activeIncomingImageId;
  final Map<String, List<Uint8List>> _txImageChunks = {};
  final Map<String, int> _audioLastSeenMs = {};
  final Map<String, int> _imageLastSeenMs = {};
  final Map<String, int> _imagePendingDoneCrc = {};
  final Map<String, int> _audioPendingDoneCrc = {};
  final Map<String, Completer<void>> _doneAckWaiters = {};
  final Map<String, Completer<void>> _chunkAckWaiters = {};
  final Map<String, int> _sentImageDoneCrc = {};
  final Map<String, int> _sentImageDoneTotal = {};
  final Map<String, int> _sentAudioDoneCrc = {};
  final Map<String, int> _sentAudioDoneTotal = {};
  final Map<String, List<int>> _mediaCache = {};
  final Map<String, int> _mediaChunkSize = {};
  final Map<String, int> _mediaTotalChunks = {};
  final Map<String, String> _mediaChunkType = {};
  final Map<String, Map<int, int>> _cnakRetryCount = {};
  final Map<String, Map<int, int>> _cnakLastMs = {};
  final Map<String, Map<int, int>> _audioCnakRetryCount = {};
  final Map<String, Map<int, int>> _audioCnakLastMs = {};
  final Map<String, _TextTxCacheEntry> _textTxCache = {};
  final List<_GatewayPeer> _gatewayPeers = [];
  int? _selectedPeerId;
  String? _selectedPeerName;
  int? _activeInboundPeerId;
  Completer<List<_GatewayPeer>>? _discoverPeersCompleter;
  Completer<_GatewayPeer?>? _selectPeerCompleter;
 
  final AudioRecorder _audioRecorder = AudioRecorder();
  String? _recordingPath;
  bool _isRecordingAudio = false;
  final List<int> _incomingPacketBuffer = [];
  bool _isSendingMedia = false;
  bool isReady = false;
  Timer? _retryTimer;
  Timer? _imageCleanupTimer;
  Timer? _recordStopTimer;
  Future<void> _writeQueue = Future.value();

  StreamSubscription? _notifySubscription;
  StreamSubscription? _connectionSubscription;
  bool _ownsConnection = false;

  @override
  void initState() {
    super.initState();
    _selectedPeerId = widget.initialPeerId;
    _selectedPeerName = widget.initialPeerName;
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
    _audioRecorder.dispose();
    _scrollController.dispose();
    if (_ownsConnection) {
      widget.device.disconnect();
    }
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
 if (!await _ensurePeerSelected()) return;

 if (!_canStart(MediaMode.image)) {
  _log("sendImage blocked by mode=$_mediaMode");
  return;
}

await _resetMedia();
_mediaMode = MediaMode.image;
_markImageActivity("send_image_start");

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
    _markImageActivity("send_image_end");
  }
}

  Future<_CompressedImageResult> _compressSenderImageWithCv2(File file) async {
    return _compressSenderImage(
      file: file,
      maxDimension: _maxDimension,
      targetSizeKb: _targetSizeKb,
    );
  }
  Future<_CompressedImageResult>
    _compressUntilPacketLimit(File file) async {

  int dimension = _maxDimension;
  int targetKb = _targetSizeKb;
  final targetBytes = _targetSizeKb * 1024;

  _CompressedImageResult result =
      await _compressSenderImageWithCv2(file);

  int packets =
      _estimatePacketCount(result.bytes.length);
  bool withinSize =
      result.bytes.isNotEmpty &&
      result.bytes.length <= targetBytes;

  _log(
      "INITIAL packets=$packets bytes=${result.bytes.length} withinSize=$withinSize");

  int iteration = 0;

  while ((packets > _maxAllowedPackets || !withinSize) &&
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

    result = await _compressSenderImage(
      file: file,
      maxDimension: dimension,
      targetSizeKb: targetKb,
    );

    packets =
        _estimatePacketCount(result.bytes.length);
    withinSize =
        result.bytes.isNotEmpty &&
        result.bytes.length <= targetBytes;

    _log(
        "AFTER recompress packets=$packets bytes=${result.bytes.length} withinSize=$withinSize");
  }

  _log(
      "FINAL packets=$packets bytes=${result.bytes.length} withinSize=$withinSize");

  return result;
}
  Future<_CompressedImageResult> _compressReceiverImageWithCv2(
    Uint8List bytes,
  ) async {
    try {
      final whatsappBytes = await _whatsappStyleOptimizeBytes(bytes);
      if (whatsappBytes.isNotEmpty) {
        _log("receiver whatsapp-style compression success bytes=${whatsappBytes.length}");
        return _CompressedImageResult(bytes: whatsappBytes, extension: "avif");
      }
    } catch (e) {
      _log("receiver whatsapp-style compression failed: $e");
    }

    _log("receiver compression fallback to cv2");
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
      _log("receiver cv2 fallback compression failed: $e");
    }

    return _CompressedImageResult(bytes: Uint8List(0), extension: "avif");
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
      "conversationId": _conversationId,
      "retryCount": 0,
      "lastAttempt": 0
    });
    _loadMessagesFromDB();

    _isSendingMedia = true;
    try {
      await _sendImageChunks(
        id: id,
        bytes: bytes,
        extension: extension,
      );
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

  Future<void> _sendImageStartPacket({
    required String id,
    required int total,
    required String extension,
  }) async {
    final header = BytesBuilder(copy: false)
      ..add(_string8(id))
      ..add(_u16Bytes(total))
      ..add(_string8(extension));
    await _writeMediaTransportPacket(
      _buildTransportPacket(
        type: _packetImageStart,
        header: header.takeBytes(),
      ),
    );
  }

  Future<void> _sendImageChunkPacket({
    required String id,
    required int seq,
    required int total,
    required Uint8List chunk,
  }) async {
    final header = BytesBuilder(copy: false)
      ..add(_string8(id))
      ..add(_u16Bytes(seq))
      ..add(_u16Bytes(total))
      ..add(_u32Bytes(_crc32(chunk)));
    await _writeMediaTransportPacket(
      _buildTransportPacket(
        type: _packetImageChunk,
        header: header.takeBytes(),
        payload: chunk,
      ),
    );
  }

  Future<void> _sendImageDonePacket({
    required String id,
    required int total,
    required int imageCrc,
  }) async {
    _sentImageDoneTotal[id] = total;
    _sentImageDoneCrc[id] = imageCrc;
    final header = BytesBuilder(copy: false)
      ..add(_string8(id))
      ..add(_u16Bytes(total))
      ..add(_u32Bytes(imageCrc));
    await _writeMediaTransportPacket(
      _buildTransportPacket(
        type: _packetImageDone,
        header: header.takeBytes(),
      ),
    );
  }

  Future<void> _sendImageCackPacket({
    required String id,
    required int seq,
  }) async {
    final header = BytesBuilder(copy: false)
      ..add(_string8(id))
      ..add(_u16Bytes(seq));
    await _writeMediaTransportPacket(
      _buildTransportPacket(type: _packetImageCack, header: header.takeBytes()),
    );
  }

  Future<void> _sendImageCnakPacket({
    required String id,
    required int seq,
  }) async {
    final header = BytesBuilder(copy: false)
      ..add(_string8(id))
      ..add(_u16Bytes(seq));
    await _writeMediaTransportPacket(
      _buildTransportPacket(type: _packetImageCnak, header: header.takeBytes()),
    );
  }
  Future<void> _sendImageCnakBatchPacket({
    required String id,
    required List<int> seqs,
  }) async {
    if (seqs.isEmpty) return;
    await _writeMediaTransportPacket(
      _buildTransportPacket(
        type: _packetImageCnakBatch,
        header: _string8(id),
        payload: _u16ListBytes(seqs),
      ),
    );
  }

  Future<void> _sendImageDackPacket(String id) async {
    await _writeMediaTransportPacket(
      _buildTransportPacket(
        type: _packetImageDack,
        header: _string8(id),
      ),
    );
  }
  Future<void> _sendAudioCnakBatchPacket({
    required String id,
    required List<int> seqs,
  }) async {
    if (seqs.isEmpty) return;
    await _writeMediaTransportPacket(
      _buildTransportPacket(
        type: _packetAudioCnakBatch,
        header: _string8(id),
        payload: _u16ListBytes(seqs),
      ),
    );
  }

  Future<void> _sendImageChunksLegacy({
    required String id,
    required List<int> bytes,
    String extension = "avif",
  }) async {
    if (targetChar == null) {
      _log("sendImageChunks skipped: targetChar null id=$id");
      return;
    }

    const int chunkSize = _imageChunkSizeBytes;
    const Duration interChunkDelay = Duration(milliseconds: 100);
    final chunks = <Uint8List>[];
    for (int i = 0; i < bytes.length; i += chunkSize) {
      final end = (i + chunkSize > bytes.length) ? bytes.length : i + chunkSize;
      chunks.add(Uint8List.fromList(bytes.sublist(i, end)));
    }
    final total = chunks.length;
    _log("sendImageChunks start id=$id bytes=${bytes.length} total=$total");
    _isSendingMedia = true;

    try {
      await _sendImageStartPacket(id: id, total: total, extension: extension);

      for (int i = 0; i < total; i++) {
        final chunk = chunks[i];
        await _sendImageChunkPacket(
          id: id,
          seq: i,
          total: total,
          chunk: chunk,
        );
        _log("img chunk sent id=$id seq=$i bytes=${chunk.length}");

        await Future.delayed(interChunkDelay);
      }

      final imageCrc = _crc32(bytes);
      final doneCompleter = Completer<void>();
      _doneAckWaiters[id] = doneCompleter;
      await _sendImageDonePacket(id: id, total: total, imageCrc: imageCrc);
      _log("img done sent id=$id total=$total crc=$imageCrc");

      try {
        await doneCompleter.future.timeout(const Duration(seconds: 12));
        _log("img done ack id=$id");
        await DatabaseService.updateStatus(id, "delivered");
      } catch (_) {
        _log("img done ack timeout id=$id");
        await DatabaseService.updateStatus(id, "failed");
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

  Future<void> _sendImageChunks({
    required String id,
    required List<int> bytes,
    String extension = "avif",
  }) async {
    if (targetChar == null) {
      _log("sendImageChunks skipped: targetChar null id=$id");
      return;
    }

    const int chunkSize = _imageChunkSizeBytes;
    const Duration interChunkDelay = Duration(milliseconds: 100);
    final chunks = <Uint8List>[];
    for (int i = 0; i < bytes.length; i += chunkSize) {
      final end = (i + chunkSize > bytes.length) ? bytes.length : i + chunkSize;
      chunks.add(Uint8List.fromList(bytes.sublist(i, end)));
    }
    final total = chunks.length;
    _log("sendImageChunks start id=$id bytes=${bytes.length} total=$total");
    _isSendingMedia = true;

    try {
      await _sendImageStartPacket(id: id, total: total, extension: extension);

      for (int i = 0; i < total; i++) {
        final chunk = chunks[i];
        await _sendImageChunkPacket(
          id: id,
          seq: i,
          total: total,
          chunk: chunk,
        );
        _log("img chunk sent id=$id seq=$i bytes=${chunk.length}");
        await Future.delayed(interChunkDelay);
      }

      final imageCrc = _crc32(bytes);
      final doneCompleter = Completer<void>();
      _doneAckWaiters[id] = doneCompleter;
      await _sendImageDonePacket(id: id, total: total, imageCrc: imageCrc);
      _log("img done sent id=$id total=$total crc=$imageCrc");

      try {
        await doneCompleter.future.timeout(const Duration(seconds: 12));
        _log("img done ack id=$id");
        await DatabaseService.updateStatus(id, "delivered");
      } catch (_) {
        _log("img done ack timeout id=$id");
        await DatabaseService.updateStatus(id, "failed");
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

  Future<bool> _resendImageDoneOnly(String id) async {
    final total = _sentImageDoneTotal[id];
    final imageCrc = _sentImageDoneCrc[id];
    if (total == null || imageCrc == null) {
      _log("img done-only retry skipped id=$id reason=missing-cache");
      return false;
    }

    final doneCompleter = Completer<void>();
    _doneAckWaiters[id] = doneCompleter;
    await _sendImageDonePacket(id: id, total: total, imageCrc: imageCrc);
    _log("img done-only retry sent id=$id total=$total crc=$imageCrc");

    try {
      await doneCompleter.future.timeout(const Duration(seconds: 8));
      _log("img done-only ack id=$id");
      await DatabaseService.updateStatus(id, "delivered");
      return true;
    } catch (_) {
      _log("img done-only ack timeout id=$id");
      return false;
    } finally {
      if (_doneAckWaiters[id] == doneCompleter) {
        _doneAckWaiters.remove(id);
      }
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
    await _audioStabilizationCooldown();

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
        Timer(const Duration(seconds: 7), () {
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
  if (!await _ensurePeerSelected()) return;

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
    final rawPcmBytes = _extractPcmFromWav(wavBytes);
    final pcmBytes = _enhanceRecordedTxPcm(rawPcmBytes);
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
      "conversationId": _conversationId,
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

    if (ascii.decode(wavBytes.sublist(0, 4), allowInvalid: true) != "RIFF" ||
        ascii.decode(wavBytes.sublist(8, 12), allowInvalid: true) != "WAVE") {
      return Uint8List.sublistView(wavBytes, 44);
    }

    final bd = ByteData.sublistView(wavBytes);
    int offset = 12;

    while (offset + 8 <= wavBytes.length) {
      final chunkId =
          ascii.decode(wavBytes.sublist(offset, offset + 4), allowInvalid: true);
      final chunkSize = bd.getUint32(offset + 4, Endian.little);
      final dataStart = offset + 8;

      if (chunkId == "data") {
        if (dataStart >= wavBytes.length) return Uint8List(0);
        final end = dataStart + chunkSize;
        if (end > wavBytes.length) {
          return Uint8List.sublistView(wavBytes, dataStart);
        }
        return Uint8List.sublistView(wavBytes, dataStart, end);
      }

      final next = dataStart + chunkSize + (chunkSize.isOdd ? 1 : 0);
      if (next <= offset) break;
      offset = next;
    }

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
    try {
      final parts = line.split("|");
      if (parts.length < 2) return;

      final domain = parts[0];
      final type = parts[1];

      if (domain == "T") {
        if (type == "ACK" || type == "CNAK") {
          final packetType = type == "ACK" ? _packetTextAck : _packetTextCnak;
          await _writeTransportPacket(
            _buildTransportPacket(
              type: packetType,
              header: _string8(parts[2]),
            ),
          );
          return;
        }
      } else if (domain == "A") {
        if (type == "CHUNK" && parts.length >= 7) {
          final id = parts[2];
          final seq = int.parse(parts[3]);
          final total = int.parse(parts[4]);
          final crc = int.parse(parts[5]);
          final payload = Uint8List.fromList(base64Decode(parts.sublist(6).join("|")));
          final header = BytesBuilder(copy: false)
            ..add(_string8(id))
            ..add(_u16Bytes(seq))
            ..add(_u16Bytes(total))
            ..add(_u32Bytes(crc));
          await _writeMediaTransportPacket(
            _buildTransportPacket(
              type: _packetAudioChunk,
              header: header.takeBytes(),
              payload: payload,
            ),
          );
          return;
        }
        if (type == "DONE" && parts.length >= 5) {
          final header = BytesBuilder(copy: false)
            ..add(_string8(parts[2]))
            ..add(_u16Bytes(int.parse(parts[3])))
            ..add(_u32Bytes(int.parse(parts[4])));
          await _writeMediaTransportPacket(
            _buildTransportPacket(type: _packetAudioDone, header: header.takeBytes()),
          );
          return;
        }
        if ((type == "CACK" || type == "CNAK") && parts.length >= 4) {
          final packetType = type == "CACK" ? _packetAudioCack : _packetAudioCnak;
          final header = BytesBuilder(copy: false)
            ..add(_string8(parts[2]))
            ..add(_u16Bytes(int.parse(parts[3])));
          await _writeMediaTransportPacket(
            _buildTransportPacket(type: packetType, header: header.takeBytes()),
          );
          return;
        }
        if (type == "DACK" && parts.length >= 3) {
          await _writeMediaTransportPacket(
            _buildTransportPacket(type: _packetAudioDack, header: _string8(parts[2])),
          );
          return;
        }
      }

      _log("writeRawLine unsupported binary mapping: $line");
    } catch (e) {
      _log("writeRawLine error: $e");
    }
  }

  Future<void> _sendMediaChunksLegacy({
    required String id,
    required List<int> bytes,
    required String chunkType,
    required String doneType,
  }) async {
    if (targetChar == null) {
      _log("sendMediaChunks skipped: targetChar null id=$id");
      return;
    }

    const int chunkSize = 60;
    const int maxChunkRetry = 0;

    final total = (bytes.length / chunkSize).ceil();
    _log("sendMediaChunks start id=$id type=$chunkType done=$doneType bytes=${bytes.length} total=$total");
    _isSendingMedia = true;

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

  final chunkCrc = _crc32(chunk);
  await _writeRawLine("A|CHUNK|$id|$i|$total|$chunkCrc|${base64Encode(chunk)}");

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
          _clearAckStateForId(id);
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
      final mediaCrc = _crc32(bytes);
      await _writeRawLine("A|DONE|$id|$total|$mediaCrc");

      try {
        await doneCompleter.future.timeout(const Duration(seconds: 6));
        _log("done ack id=$id");
        await DatabaseService.updateStatus(id, "delivered");
      } catch (_) {
        _log("done ack timeout id=$id");
        _clearAckStateForId(id);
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
    if ((_selectedPeerId ?? widget.initialPeerId) == null) return;

    final pending = await DatabaseService.getPendingMessagesForConversation(
      _conversationId,
    );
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
  await _sendTextWithCrc(
    id: id,
    timestamp: timestamp,
    text: text,
  );
}
Future<void> resendImage(String id, String path) async {
  _log("resendImage id=$id path=$path");

  if (await _resendImageDoneOnly(id)) {
    _loadMessagesFromDB();
    return;
  }

  final file = File(path);
  if (!file.existsSync()) return;

  final bytes = await file.readAsBytes();
  final dot = path.lastIndexOf('.');
  final extension =
      (dot >= 0 && dot + 1 < path.length) ? path.substring(dot + 1).toLowerCase() : "bin";
  try {
    await _sendImageChunks(
      id: id,
      bytes: bytes,
      extension: extension,
    );
  } catch (_) {
    _log("resendImage failed id=$id");
    await DatabaseService.updateStatus(id, "failed");
    _loadMessagesFromDB();
  } finally {
    _loadMessagesFromDB();
  }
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

    const int chunkSize = 60;
    final total = (bytes.length / chunkSize).ceil();
    _log("sendMediaChunks start id=$id type=$chunkType done=$doneType bytes=${bytes.length} total=$total");
    _isSendingMedia = true;

    try {
      for (int i = 0; i < total; i++) {
        int start = i * chunkSize;
        int end = start + chunkSize;
        if (end > bytes.length) end = bytes.length;
        final chunk = bytes.sublist(start, end);
        final chunkCrc = _crc32(chunk);
        await _writeRawLine("A|CHUNK|$id|$i|$total|$chunkCrc|${base64Encode(chunk)}");
        _log("audio chunk sent id=$id seq=$i bytes=${chunk.length}");
        await Future.delayed(const Duration(milliseconds: 20));
      }

      final doneCompleter = Completer<void>();
      _doneAckWaiters[id] = doneCompleter;
      final mediaCrc = _crc32(bytes);
      _sentAudioDoneTotal[id] = total;
      _sentAudioDoneCrc[id] = mediaCrc;
      await _writeRawLine("A|DONE|$id|$total|$mediaCrc");
      _log("audio done sent id=$id total=$total crc=$mediaCrc");

      try {
        await doneCompleter.future.timeout(const Duration(seconds: 12));
        _log("audio final dack id=$id");
        await DatabaseService.updateStatus(id, "delivered");
      } catch (_) {
        _log("audio final dack timeout id=$id");
        await DatabaseService.updateStatus(id, "failed");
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

  Future<bool> _resendAudioDoneOnly(String id) async {
    final total = _sentAudioDoneTotal[id];
    final mediaCrc = _sentAudioDoneCrc[id];
    if (total == null || mediaCrc == null) {
      _log("audio done-only retry skipped id=$id reason=missing-cache");
      return false;
    }

    final doneCompleter = Completer<void>();
    _doneAckWaiters[id] = doneCompleter;
    await _writeRawLine("A|DONE|$id|$total|$mediaCrc");
    _log("audio done-only retry sent id=$id total=$total crc=$mediaCrc");

    try {
      await doneCompleter.future.timeout(const Duration(seconds: 8));
      _log("audio done-only dack id=$id");
      await DatabaseService.updateStatus(id, "delivered");
      return true;
    } catch (_) {
      _log("audio done-only dack timeout id=$id");
      return false;
    } finally {
      if (_doneAckWaiters[id] == doneCompleter) {
        _doneAckWaiters.remove(id);
      }
    }
  }

Future<void> resendAudio(String id, String path) async {
  _log("resendAudio id=$id path=$path");
  if (await _resendAudioDoneOnly(id)) {
    _loadMessagesFromDB();
    return;
  }
  final file = File(path);
  if (!file.existsSync()) return;

  final wavBytes = await file.readAsBytes();
  final rawPcmBytes = _extractPcmFromWav(wavBytes);
  final pcmBytes = _enhanceRecordedTxPcm(rawPcmBytes);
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
        _imageExtension.remove(id);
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

  Future<void> _onImageComplete(
    String id,
    List<int> fullBytes, {
    String extension = "bin",
  }) async {
    _log("onImageComplete id=$id bytes=${fullBytes.length}");
    final alreadySaved = await DatabaseService.messageExists(id);
    if (alreadySaved) return;
    final dir = await getApplicationDocumentsDirectory();
    final file = File("${dir.path}/$id.$extension");
    await file.writeAsBytes(fullBytes);
    _log("image saved id=$id path=${file.path} bytes=${fullBytes.length}");

    await DatabaseService.insertMessage({
      "id": id,
      "text": file.path,
      "timestamp": DateTime.now().millisecondsSinceEpoch,
      "status": "delivered",
      "fromUser": "REMOTE",
      "isImage": 1,
      "conversationId": _incomingConversationId,
    });

    await _notifyIncoming("Image received");

    _loadMessagesFromDB();
  }

  Future<void> _onNotifyData(List<int> data) async {
    _log("notify bytes=${data.length}");
    _incomingPacketBuffer.addAll(data);

    while (true) {
      if (_incomingPacketBuffer.length < _transportPrefixBytes) {
        break;
      }

      if (_incomingPacketBuffer[0] != _transportMagicLo ||
          _incomingPacketBuffer[1] != _transportMagicHi) {
        _incomingPacketBuffer.removeAt(0);
        continue;
      }

      final headerLen = _incomingPacketBuffer[4];
      final payloadLen = _incomingPacketBuffer[5] | (_incomingPacketBuffer[6] << 8);
      final totalLen = _transportPrefixBytes + headerLen + payloadLen;
      if (totalLen > 8192) {
        _log("dropping oversized transport packet total=$totalLen");
        _incomingPacketBuffer.clear();
        break;
      }
      if (_incomingPacketBuffer.length < totalLen) {
        break;
      }

      final packetBytes = Uint8List.fromList(_incomingPacketBuffer.sublist(0, totalLen));
      _incomingPacketBuffer.removeRange(0, totalLen);
      final packet = _decodeTransportPacket(packetBytes);
      if (packet == null) {
        continue;
      }
      await _dispatchTransportPacket(packet);
    }
  }

  Future<void> _handleImageStartBinary({
    required String id,
    required int total,
    required String extension,
  }) async {
    if (id.isEmpty || total <= 0) return;
    _markImageActivity("recv_img_start");
    _activeIncomingImageId = id;
    _imageBuffer[id] = List.generate(total, (_) => Uint8List(0));
    _imageTotal[id] = total;
    _imageExtension[id] = extension.isEmpty ? "bin" : extension;
    _imageLastSeenMs[id] = DateTime.now().millisecondsSinceEpoch;
    _imagePendingDoneCrc.remove(id);
    _log("IMG_START id=$id total=$total ext=$extension");
  }

  Future<void> _handleImageChunkBinary({
    required String id,
    required int seq,
    required int total,
    required int expectedCrc,
    required Uint8List payload,
  }) async {
    _log("IMG_CHUNK recv id=$id seq=$seq total=$total bytes=${payload.length} expectedCrc=$expectedCrc");
    if (id.isEmpty || total <= 0 || seq < 0 || seq >= total) return;
    final actualCrc = _crc32(payload);
    if (actualCrc != expectedCrc) {
      _log("img chunk crc mismatch id=$id seq=$seq expected=$expectedCrc actual=$actualCrc");
      return;
    }

    final alreadySaved = await DatabaseService.messageExists(id);
    if (alreadySaved) {
      _log("IMG_CHUNK already saved id=$id seq=$seq");
      await _sendImageDackPacket(id);
      _log("img dack re-sent from duplicate chunk id=$id seq=$seq");
      return;
    }

    _imageBuffer.putIfAbsent(id, () => List.generate(total, (_) => Uint8List(0)));
    if (_imageBuffer[id]!.length != total) {
      _imageBuffer[id] = List.generate(total, (_) => Uint8List(0));
    }
    _imageTotal[id] = total;
    _imageLastSeenMs[id] = DateTime.now().millisecondsSinceEpoch;

    if (_imageBuffer[id]![seq].isEmpty) {
      _imageBuffer[id]![seq] = Uint8List.fromList(payload);
    }

    _log("IMG_CHUNK stored id=$id seq=$seq");
    await _tryFinalizePendingImage(id);
  }

  Future<void> _tryFinalizePendingImage(String id) async {
    final expectedCrc = _imagePendingDoneCrc[id];
    final total = _imageTotal[id];
    final chunks = _imageBuffer[id];
    if (expectedCrc == null || total == null || chunks == null) return;
    if (chunks.length != total || chunks.any((chunk) => chunk.isEmpty)) return;

    final full = <int>[];
    for (final chunk in chunks) {
      full.addAll(chunk);
    }

    final actualCrc = _crc32(full);
    if (actualCrc != expectedCrc) {
      _log("img finalize crc mismatch id=$id expected=$expectedCrc actual=$actualCrc");
      return;
    }

    _imagePendingDoneCrc.remove(id);
    _imageBuffer.remove(id);
    _imageTotal.remove(id);
    final ext = _imageExtension.remove(id) ?? "bin";
    _imageLastSeenMs.remove(id);
    if (_activeIncomingImageId == id) {
      _activeIncomingImageId = null;
    }
    _markImageActivity("recv_img_done");

    await _onImageComplete(id, full, extension: ext);
    await _sendImageDackPacket(id);
    _log("img dack sent id=$id");
    _loadMessagesFromDB();
  }

  Future<void> _handleImageDoneBinary({
    required String id,
    required int total,
    required int expectedCrc,
  }) async {
    if (id.isEmpty || total <= 0) return;
    _log("IMG_DONE id=$id total=$total expectedCrc=$expectedCrc");
    final alreadySaved = await DatabaseService.messageExists(id);
    if (alreadySaved) {
      await _sendImageDackPacket(id);
      _log("img dack re-sent from duplicate done id=$id");
      return;
    }
    if (!_imageBuffer.containsKey(id) || _imageBuffer[id]!.length != total) {
      _log("img done ignored id=$id reason=missing-start");
      return;
    }
    _imagePendingDoneCrc[id] = expectedCrc;

    final missing = <int>[];
    for (int i = 0; i < total; i++) {
      if (_imageBuffer[id]![i].isEmpty) {
        missing.add(i);
      }
    }

    if (missing.isNotEmpty) {
      _log("img done missing chunks id=$id missing=${missing.join(',')}");
      return;
    }
    _log("img finalize ready id=$id convo=$_incomingConversationId");
    await _tryFinalizePendingImage(id);
  }

  Future<void> _handleImageAckBinary({
    required String id,
    required int seq,
  }) async {
    _log("image app cack ignored id=$id seq=$seq");
  }

  Future<void> _handleImageCnakBinary({
    required String id,
    required int seq,
  }) async {
    _log("image app cnak ignored id=$id seq=$seq");
  }
  Future<void> _handleImageCnakBatchBinary({
    required String id,
    required List<int> seqs,
  }) async {
    _log("image app cnak batch ignored id=$id count=${seqs.length}");
  }

  Future<void> _handleImageDackBinary(String id) async {
    _log("IMG_DACK recv id=$id");
    final waiter = _doneAckWaiters[id];
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
      _log("img dack matched id=$id");
    }
  }

  Future<void> _handleImagePipePacket(String line) async {
    _log("legacy string image packet ignored: $line");
  }

 

  // ===============================
  // LOAD FROM DATABASE
  // ===============================

 Future<void> _loadMessagesFromDB() async {
  if ((_selectedPeerId ?? widget.initialPeerId) == null) {
    if (!mounted) return;
    setState(() {
      chatMessages.clear();
    });
    return;
  }

  final data = await DatabaseService.getMessagesForConversation(_conversationId);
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
      final state = await widget.device.connectionState.first;
      if (state != BluetoothConnectionState.connected) {
        await widget.device.connect(autoConnect: false);
        _ownsConnection = true;
        _log("device connect attempted");
      } else {
        _log("device already connected, reusing existing link");
      }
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
              _markGatewayMediaReady(source: "ble_connect");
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
    if (!await _ensurePeerSelected()) return;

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
      "fromUser": "ME",
      "conversationId": _conversationId,
    });

    await _sendTextWithCrc(
      id: id,
      timestamp: message["ts"] as int,
      text: trimmed,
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
        actions: [
          IconButton(
            icon: const Icon(Icons.people_alt_outlined),
            onPressed: isReady ? _openPeerPicker : null,
          ),
        ],
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.device.platformName),
            Text(
              _selectedPeerId != null
                  ? "Peer ${_selectedPeerName ?? _selectedPeerId} • ${isReady ? "Ready" : "Syncing..."}"
                  : (isReady ? "Select Heltec peer" : "Syncing..."),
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
                onLongPressEnd: isReady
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

  const MessageBubble({
    required this.content,
    required this.isImage,
    required this.isAudio,
    required this.isMe,
    required this.time,
    required this.status,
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
      messageWidget = AudioMessagePlayer(
        path: content,
        isMe: isMe,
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

class AudioMessagePlayer extends StatefulWidget {
  final String path;
  final bool isMe;

  const AudioMessagePlayer({
    required this.path,
    required this.isMe,
    super.key,
  });

  @override
  State<AudioMessagePlayer> createState() => _AudioMessagePlayerState();
}

class _AudioMessagePlayerState extends State<AudioMessagePlayer> {
  late final AudioPlayer _player;
  StreamSubscription<Duration>? _durationSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<PlayerState>? _stateSub;
  Duration _duration = Duration.zero;
  Duration _position = Duration.zero;
  bool _isPlaying = false;

  @override
  void initState() {
    super.initState();
    _player = AudioPlayer();

    _durationSub = _player.onDurationChanged.listen((d) {
      if (!mounted) return;
      setState(() => _duration = d);
    });

    _positionSub = _player.onPositionChanged.listen((p) {
      if (!mounted) return;
      setState(() => _position = p);
    });

    _stateSub = _player.onPlayerStateChanged.listen((state) {
      if (!mounted) return;
      final playing = state == PlayerState.playing;
      setState(() => _isPlaying = playing);
      if (state == PlayerState.completed) {
        setState(() => _position = Duration.zero);
      }
    });
  }

  @override
  void dispose() {
    _durationSub?.cancel();
    _positionSub?.cancel();
    _stateSub?.cancel();
    _player.dispose();
    super.dispose();
  }

  Future<void> _togglePlay() async {
    if (_isPlaying) {
      await _player.pause();
      return;
    }
    if (_position > Duration.zero && _position < _duration) {
      await _player.resume();
    } else {
      await _player.play(DeviceFileSource(widget.path));
    }
  }

  String _format(Duration d) {
    final totalSeconds = d.inSeconds;
    final m = totalSeconds ~/ 60;
    final s = totalSeconds % 60;
    return "${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}";
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.isMe ? Colors.white : Colors.black87;
    final maxMs = _duration.inMilliseconds;
    final posMs = _position.inMilliseconds.clamp(0, maxMs == 0 ? 1 : maxMs);
    final progress = maxMs == 0 ? 0.0 : posMs / maxMs;

    return SizedBox(
      width: 210,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              InkWell(
                onTap: _togglePlay,
                child: Icon(
                  _isPlaying ? Icons.pause_circle_filled : Icons.play_circle_fill,
                  color: color,
                  size: 30,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                _isPlaying ? "Playing" : "Audio Message",
                style: TextStyle(
                  color: color,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          LinearProgressIndicator(
            value: progress,
            minHeight: 4,
            backgroundColor:
                widget.isMe ? Colors.white24 : Colors.black12,
            valueColor: AlwaysStoppedAnimation<Color>(
              widget.isMe ? Colors.white : Colors.blue,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            "${_format(_position)} / ${_format(_duration)}",
            style: TextStyle(
              color: widget.isMe ? Colors.white70 : Colors.black54,
              fontSize: 11,
            ),
          ),
        ],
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

class _TextTxCacheEntry {
  final int timestamp;
  final String text;
  final int crc;

  const _TextTxCacheEntry({
    required this.timestamp,
    required this.text,
    required this.crc,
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
