import 'dart:io';
import 'dart:async';
import 'dart:typed_data';
import 'dart:isolate';
import 'dart:ffi' as ffi;
import 'package:flutter/material.dart';
import 'package:ffi/ffi.dart';
import 'constants.dart';
import 'native_bridge.dart';
import 'package:image/image.dart' as img;

class ScreenViewer extends StatefulWidget {
  final SkyDeskEngine engine;
  final Stream<void> ackStream;
  final String currentId;
  final bool isMicOpen;

  const ScreenViewer({
    super.key,
    required this.engine,
    required this.ackStream,
    required this.currentId,
    required this.isMicOpen,
  });

  @override
  State<ScreenViewer> createState() => _ScreenViewerState();
}

class _ScreenViewerState extends State<ScreenViewer> {
  bool _busy = false;
  Socket? _dataSocket;
  bool _isDataSending = false;
  Timer? _loopTimer;

  String _incomingBuffer = "";

  static const double _captureScale = 0.75;
  static const int _jpegQuality = 75;

  Isolate? _encoderIsolate;
  SendPort? _encoderSendPort;
  final ReceivePort _mainReceivePort = ReceivePort();
  Completer<Uint8List>? _pendingEncode;
  bool _isolateReady = false;

  @override
  void initState() {
    super.initState();
    debugPrint("🚀 [VIEWER] ScreenViewer başlatıldı.");
    _startEncoderIsolate().then((_) {
      _initDataChannel();
    });
  }

  Future<void> _startEncoderIsolate() async {
    _encoderIsolate = await Isolate.spawn(_encoderIsolateEntry, _mainReceivePort.sendPort);
    final Completer<void> readyCompleter = Completer<void>();

    _mainReceivePort.listen((message) {
      if (message is SendPort) {
        _encoderSendPort = message;
        _isolateReady = true;
        if (!readyCompleter.isCompleted) readyCompleter.complete();
      } else if (message is Uint8List) {
        _pendingEncode?.complete(message);
      }
    });

    await readyCompleter.future;
    debugPrint("✅ [VIEWER] Encoder isolate hazır.");
  }

  Future<Uint8List> _encodeViaIsolate(Map<String, dynamic> params) async {
    _pendingEncode = Completer<Uint8List>();
    _encoderSendPort!.send(params);
    return _pendingEncode!.future;
  }

 void _initDataChannel() async {
  String mainId = widget.currentId;
  if (mainId.isEmpty || mainId == "ERROR") {
    mainId = "${(Platform.localHostname.hashCode.abs() % 900000000) + 100000000}";
  }

  try {
    _dataSocket = await Socket.connect(AppConstants.serverIp, AppConstants.serverPort);
    _dataSocket!.setOption(SocketOption.tcpNoDelay, true);

    String regCmd = "REG:${mainId}_DATA:B\n";
    debugPrint("📤 [VIEWER] Veri kanalı kayıt gönderiliyor: $regCmd");
    _dataSocket!.write(regCmd);
    await _dataSocket!.flush();

    debugPrint("✅ [VIEWER] Veri kanalı kaydı başarılı!");

    _dataSocket!.listen(
      (Uint8List chunk) {
            debugPrint("📥 [RAW GELEN VERİ] ${chunk.length} byte: ${String.fromCharCodes(chunk).replaceAll('\n', '\\n').replaceAll('\r', '\\r')}");

        _incomingBuffer += String.fromCharCodes(chunk);
        int idx;
        while ((idx = _incomingBuffer.indexOf('\n')) != -1) {
          final line = _incomingBuffer.substring(0, idx).trim();
          _incomingBuffer = _incomingBuffer.substring(idx + 1);
          if (line == "ACK") {
            debugPrint("⚡ [${DateTime.now().toIso8601String()}] ACK ALINDI -> _capture() tetikleniyor");
            _capture();
          }
        }
      },
      onError: (e) {
        debugPrint("❌ [VIEWER] Veri soketi hata: $e");
        _handleSocketFailure();
      },
      onDone: () {
        debugPrint("❌ [VIEWER] Veri soketi kapandı (onDone).");
        _handleSocketFailure();
      },
    );

    _capture();

    // 🧪 TEST: geçici olarak 10 saniyeye çıkarıldı — ACK gerçekten çalışıyorsa
    // bu hiç tetiklenmemeli, tetiklenirse ACK ulaşmıyor demektir.
    _loopTimer?.cancel();
    _loopTimer = Timer.periodic(const Duration(seconds: 10), (t) {
      debugPrint("⏰ [${DateTime.now().toIso8601String()}] GÜVENLİK TIMER TETİKLENDİ (ACK gelmemiş olmalı)");
      _capture();
    });
  } catch (e) {
    debugPrint("❌ [VIEWER] Veri kanalı bağlantı hatası: $e");
    if (mounted) {
      Future.delayed(AppConstants.reconnectDelay, _initDataChannel);
    }
  }
}
  void _handleSocketFailure() {
    _loopTimer?.cancel();
    _dataSocket?.destroy();
    _dataSocket = null;
    if (mounted) {
      Future.delayed(AppConstants.reconnectDelay, _initDataChannel);
    }
  }

  Future<void> _capture() async {
    if (_dataSocket == null || !mounted || _busy || _isDataSending || !_isolateReady) return;

    _busy = true;
    final wPtr = calloc<ffi.Int32>();
    final hPtr = calloc<ffi.Int32>();

    try {
      final dynamic rawPtr = widget.engine.getFramePixels?.call(wPtr, hPtr);
      final int w = wPtr.value;
      final int h = hPtr.value;

      if (rawPtr == null || rawPtr.address == 0 || w <= 0 || h <= 0) {
        widget.engine.initializeCapture?.call();
        return;
      }

      final int purePixelSize = w * h * 4;
      final Uint8List rawPixels = ffi.Pointer<ffi.Uint8>.fromAddress(rawPtr.address).asTypedList(purePixelSize);
      final Uint8List rawPixelsCopy = Uint8List.fromList(rawPixels);

      final Stopwatch sw = Stopwatch()..start();

      final Uint8List jpegBytes = await _encodeViaIsolate({
        'width': w,
        'height': h,
        'bytes': rawPixelsCopy,
        'quality': _jpegQuality,
        'scale': _captureScale,
      });

      final int sentW = _captureScale < 1.0 ? (w * _captureScale).round() : w;
      final int sentH = _captureScale < 1.0 ? (h * _captureScale).round() : h;

      // ✅ YENİ: Kare yakalanma zaman damgası — uçtan uca gecikme ölçümü için
      final int captureTimestamp = DateTime.now().millisecondsSinceEpoch;

      // Header artık 17 byte: 1(type) + 4(size) + 2(w) + 2(h) + 8(timestamp)
      final header = ByteData(17);
      header.setUint8(0, 2);
      header.setUint32(1, jpegBytes.length, Endian.big);
      header.setUint16(5, sentW, Endian.big);
      header.setUint16(7, sentH, Endian.big);
      header.setInt64(9, captureTimestamp, Endian.big);

      _isDataSending = true;

      if (_dataSocket != null) {
        _dataSocket!.add(header.buffer.asUint8List());
        _dataSocket!.add(jpegBytes);
        await _dataSocket!.flush().timeout(
          const Duration(seconds: 3),
          onTimeout: () {
            throw TimeoutException("flush timeout");
          },
        );
        sw.stop();
        debugPrint("📸 KARE: jpeg=${jpegBytes.length}b (${sentW}x$sentH) süre=${sw.elapsedMilliseconds}ms");
      }
    } on TimeoutException catch (e) {
      debugPrint("❌ Zaman aşımı: $e");
      _handleSocketFailure();
    } on SocketException catch (e) {
      debugPrint("❌ Soket koptu: $e");
      _handleSocketFailure();
    } catch (e) {
      debugPrint("❌ Hata: $e");
    } finally {
      calloc.free(wPtr);
      calloc.free(hPtr);
      _busy = false;
      _isDataSending = false;
    }
  }

  @override
  void dispose() {
    _loopTimer?.cancel();
    _dataSocket?.destroy();
    _encoderIsolate?.kill(priority: Isolate.immediate);
    _mainReceivePort.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return const SizedBox.shrink();
  }
}

void _encoderIsolateEntry(SendPort mainSendPort) {
  final ReceivePort isolateReceivePort = ReceivePort();
  mainSendPort.send(isolateReceivePort.sendPort);

  isolateReceivePort.listen((message) {
    final params = message as Map<String, dynamic>;
    final int width = params['width'] as int;
    final int height = params['height'] as int;
    final int quality = params['quality'] as int;
    final double scale = params['scale'] as double;

    img.Image image = img.Image.fromBytes(
      width: width,
      height: height,
      bytes: (params['bytes'] as Uint8List).buffer,
      order: img.ChannelOrder.bgra,
    );

    if (scale < 1.0) {
      image = img.copyResize(
        image,
        width: (width * scale).round(),
        height: (height * scale).round(),
        interpolation: img.Interpolation.average,
      );
    }

    final jpegBytes = Uint8List.fromList(img.encodeJpg(image, quality: quality));
    mainSendPort.send(jpegBytes);
  });
}