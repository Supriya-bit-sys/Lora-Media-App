import 'dart:async';
import 'dart:convert';

class ImageTransfer {
  ImageTransfer({
    required this.writePacket,
    required this.onImageComplete,
  });

  final Future<void> Function(Map<String, dynamic> packet) writePacket;
  final Future<void> Function(String id, List<int> bytes) onImageComplete;

  // Raw bytes per chunk. Base64 expands ~4/3; keep packets small.
  static const int chunkSize = 60;
  static const int maxPacketBytes = 200;
  static const int maxMissingPerReq = 20;
  static const Duration endTimeout = Duration(seconds: 6);
  static const int maxRetry = 5;

  final Map<String, List<String>> _rxChunks = {};
  final Map<String, int> _rxTotal = {};

  final StreamController<_ImageEvent> _events =
      StreamController<_ImageEvent>.broadcast();

  Future<bool> sendImage({
    required String id,
    required List<int> bytes,
    required int ts,
  }) async {
    final chunks = <String>[];

    for (int i = 0; i < bytes.length; i += chunkSize) {
      final end = (i + chunkSize > bytes.length) ? bytes.length : i + chunkSize;
      final rawChunk = bytes.sublist(i, end);
      // Base64 EACH chunk
      chunks.add(base64Encode(rawChunk));
    }
    final total = chunks.length;
    final size = bytes.length;

    // ignore: avoid_print
    print("IMG_PROTO: start id=$id size=$size total=$total chunkSize=$chunkSize");

    await writePacket({
      "type": "IMGSTART",
      "id": id,
      "total": total,
      "ts": ts,
      "size": size,
    });
    // ignore: avoid_print
    print("IMG_PROTO: sent IMGSTART id=$id");

    for (int i = 0; i < total; i++) {
      await writePacket({
        "type": "DATA",
        "id": id,
        "seq": i,
        "total": total,
        "data": chunks[i],
      });
      // ignore: avoid_print
      print("IMG_PROTO: sent DATA id=$id seq=$i");
      await Future.delayed(const Duration(milliseconds: 20));
    }

    await writePacket({
      "type": "IMGEND",
      "id": id,
      "total": total,
    });
    // ignore: avoid_print
    print("IMG_PROTO: sent IMGEND id=$id");

    int retry = 0;
    while (retry < maxRetry) {
      final event = await _nextEvent(timeout: endTimeout);
      if (event == null) {
        retry++;
        // ignore: avoid_print
        print("IMG_PROTO: timeout waiting FINISH/REQ id=$id retry=$retry");
        await writePacket({
          "type": "IMGEND",
          "id": id,
          "total": total,
        });
        continue;
      }

      if (event.type == _ImageEventType.finish && event.id == id) {
        // ignore: avoid_print
        print("IMG_PROTO: got FINISH id=$id");
        return true;
      }

      if (event.type == _ImageEventType.req && event.id == id) {
        // ignore: avoid_print
        print("IMG_PROTO: got REQ id=$id missing=${event.missing.length}");
        for (final seq in event.missing) {
          if (seq < 0 || seq >= total) continue;
          await writePacket({
            "type": "DATA",
            "id": id,
            "seq": seq,
            "total": total,
            "data": chunks[seq],
          });
          // ignore: avoid_print
          print("IMG_PROTO: resent DATA id=$id seq=$seq");
          await Future.delayed(const Duration(milliseconds: 20));
        }
        await writePacket({
          "type": "IMGEND",
          "id": id,
          "total": total,
        });
        // ignore: avoid_print
        print("IMG_PROTO: resent IMGEND id=$id");
      }
    }
    return false;
  }

  bool handlePacket(Map<String, dynamic> packet) {
    final type = packet["type"]?.toString();
    if (type == "IMGSTART") {
      return _handleStart(packet);
    }
    if (type == "DATA") {
      return _handleData(packet);
    }
    if (type == "IMGEND") {
      return _handleEnd(packet);
    }
    if (type == "REQ") {
      return _handleReq(packet);
    }
    if (type == "FINISH") {
      return _handleFinish(packet);
    }
    return false;
  }

  bool _handleStart(Map<String, dynamic> packet) {
    final id = packet["id"]?.toString();
    final total = packet["total"];
    if (id == null || total is! int || total <= 0) return true;

    _rxChunks[id] = List.generate(total, (_) => "");
    _rxTotal[id] = total;
    // ignore: avoid_print
    print("IMG_PROTO: RX IMGSTART id=$id total=$total");
    return true;
  }

  bool _handleData(Map<String, dynamic> packet) {
    final id = packet["id"]?.toString();
    final seq = packet["seq"];
    final total = packet["total"];
    final data = packet["data"]?.toString();
    if (id == null || seq is! int || total is! int || data == null) return true;
    if (seq < 0 || seq >= total) return true;

    final list = _rxChunks[id];
    if (list == null || list.length != total) return true;

    if (list[seq].isEmpty) {
      list[seq] = data;
    }
    // ignore: avoid_print
    print("IMG_PROTO: RX DATA id=$id seq=$seq");
    return true;
  }

  bool _handleEnd(Map<String, dynamic> packet) {
    final id = packet["id"]?.toString();
    final total = packet["total"];
    if (id == null || total is! int || total <= 0) return true;

    final list = _rxChunks[id];
    if (list == null || list.length != total) return true;

    final missing = <int>[];
    for (int i = 0; i < total; i++) {
      if (list[i].isEmpty) {
        missing.add(i);
      }
    }

    if (missing.isNotEmpty) {
      writePacket({
        "type": "REQ",
        "id": id,
        "missing": missing,
      });
      // ignore: avoid_print
      print("IMG_PROTO: RX IMGEND id=$id missing=${missing.length} -> REQ");
      return true;
    }

    final fullB64 = list.join();
    List<int> bytes;
    try {
      bytes = base64Decode(fullB64);
    } catch (_) {
      return true;
    }

    _rxChunks.remove(id);
    _rxTotal.remove(id);

    writePacket({
      "type": "FINISH",
      "id": id,
      "total": total,
    });
    // ignore: avoid_print
    print("IMG_PROTO: RX IMGEND id=$id complete -> FINISH");

    onImageComplete(id, bytes);
    return true;
  }

  bool _handleReq(Map<String, dynamic> packet) {
    final id = packet["id"]?.toString();
    final missingRaw = packet["missing"];
    if (id == null || missingRaw is! List) return true;

    final missing = <int>[];
    for (final m in missingRaw) {
      if (m is int) {
        missing.add(m);
      } else if (m is String) {
        final v = int.tryParse(m);
        if (v != null) missing.add(v);
      }
    }
    _events.add(_ImageEvent.req(id: id, missing: missing));
    // ignore: avoid_print
    print("IMG_PROTO: RX REQ id=$id missing=${missing.length}");
    return true;
  }

  bool _handleFinish(Map<String, dynamic> packet) {
    final id = packet["id"]?.toString();
    if (id == null) return true;
    _events.add(_ImageEvent.finish(id: id));
    // ignore: avoid_print
    print("IMG_PROTO: RX FINISH id=$id");
    return true;
  }

  Future<_ImageEvent?> _nextEvent({required Duration timeout}) async {
    try {
      return await _events.stream.first.timeout(timeout);
    } catch (_) {
      return null;
    }
  }
}

enum _ImageEventType { req, finish }

class _ImageEvent {
  _ImageEvent._(this.type, this.id, this.missing);

  final _ImageEventType type;
  final String id;
  final List<int> missing;

  static _ImageEvent req({required String id, required List<int> missing}) {
    return _ImageEvent._(_ImageEventType.req, id, missing);
  }

  static _ImageEvent finish({required String id}) {
    return _ImageEvent._(_ImageEventType.finish, id, const []);
  }
}
