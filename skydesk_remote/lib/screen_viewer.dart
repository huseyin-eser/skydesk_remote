import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

import 'constants.dart';
import 'native_bridge.dart';
import 'protocol.dart';

/// Yayıncı tarafı: ekranı yakalar, JPEG'e çevirir ve veri kanalından gönderir.
/// Sistem sesi açıksa ses paketlerini de aynı kanaldan gönderir.
class ScreenViewer extends StatefulWidget {
  final SkyDeskEngine engine;
  final String currentId;
  final String token;
  final bool isMicOpen;

  const ScreenViewer({
    super.key,
    required this.engine,
    required this.currentId,
    required this.token,
    required this.isMicOpen,
  });

  @override
  State<ScreenViewer> createState() => _ScreenViewerState();
}

class _ScreenViewerState extends State<ScreenViewer> {
  static const double _captureScale = 0.75;
  static const int _jpegQuality = 75;
  static const Duration _encodeTimeout = Duration(seconds: 5);
  static const Duration _safetyInterval = Duration(seconds: 1);
  static const Duration _audioPollInterval = Duration(milliseconds: 20);
  static const int _maxIncomingLine = 4096;

  bool _disposed = false;
  bool _busy = false;
  bool _isDataSending = false;
  bool _hasViewer = false;
  Socket? _dataSocket;
  Timer? _loopTimer;
  Timer? _audioTimer;
  Timer? _reconnectTimer;
  String _incomingBuffer = "";

  final List<AudioChunk> _pendingAudio = [];
  int _pendingAudioBytes = 0;

  Isolate? _encoderIsolate;
  SendPort? _encoderSendPort;
  final ReceivePort _mainReceivePort = ReceivePort();
  Completer<Uint8List>? _pendingEncode;
  bool _isolateReady = false;

  @override
  void initState() {
    super.initState();
    _startEncoderIsolate().then((_) {
      if (!_disposed) _initDataChannel();
    });
    _audioTimer = Timer.periodic(_audioPollInterval, (_) => _pollAudio());
  }

  // ---------------------------------------------------------------------------
  // Encoder isolate
  // ---------------------------------------------------------------------------
  Future<void> _startEncoderIsolate() async {
    final readyCompleter = Completer<void>();
    _mainReceivePort.listen((message) {
      if (message is SendPort) {
        _encoderSendPort = message;
        _isolateReady = true;
        if (!readyCompleter.isCompleted) readyCompleter.complete();
      } else if (message is Uint8List) {
        final pending = _pendingEncode;
        _pendingEncode = null;
        if (pending != null && !pending.isCompleted) pending.complete(message);
      }
    });
    _encoderIsolate = await Isolate.spawn(_encoderIsolateEntry, _mainReceivePort.sendPort);
    await readyCompleter.future;
  }

  Future<Uint8List> _encodeViaIsolate(Map<String, dynamic> params) {
    final completer = Completer<Uint8List>();
    _pendingEncode = completer;
    _encoderSendPort!.send(params);
    // Encoder bir sebeple cevap vermezse yayın sonsuza dek takılmasın
    return completer.future.timeout(_encodeTimeout, onTimeout: () {
      if (identical(_pendingEncode, completer)) _pendingEncode = null;
      return Uint8List(0);
    });
  }

  // ---------------------------------------------------------------------------
  // Veri kanalı
  // ---------------------------------------------------------------------------
  Future<void> _initDataChannel() async {
    if (_disposed) return;
    Socket socket;
    try {
      socket = await Socket.connect(AppConstants.serverIp, AppConstants.serverPort,
          timeout: const Duration(seconds: 10));
    } catch (e) {
      debugPrint("❌ [VIEWER] Veri kanalı bağlantı hatası: $e");
      _scheduleReconnect();
      return;
    }

    // Bağlantı kurulurken ekran kapatıldıysa soketi sızdırma
    if (_disposed) {
      socket.destroy();
      return;
    }

    socket.setOption(SocketOption.tcpNoDelay, true);
    _dataSocket = socket;
    _incomingBuffer = "";
    _hasViewer = false;

    socket.write("REG:${widget.currentId}_DATA:B:${widget.token}\n");

    socket.listen(
      (Uint8List chunk) => _onData(socket, chunk),
      onError: (e) {
        debugPrint("❌ [VIEWER] Veri soketi hata: $e");
        _handleSocketFailure(socket);
      },
      onDone: () => _handleSocketFailure(socket),
      cancelOnError: true,
    );

    _loopTimer?.cancel();
    _loopTimer = Timer.periodic(_safetyInterval, (_) {
      // ACK kaybolursa akış durmasın
      if (_hasViewer) _capture();
    });
  }

  void _onData(Socket socket, Uint8List chunk) {
    if (!identical(socket, _dataSocket)) return;
    _incomingBuffer += latin1.decode(chunk);
    if (_incomingBuffer.length > _maxIncomingLine && !_incomingBuffer.contains('\n')) {
      _incomingBuffer = "";
      return;
    }
    int idx;
    while ((idx = _incomingBuffer.indexOf('\n')) != -1) {
      final line = _incomingBuffer.substring(0, idx).trim();
      _incomingBuffer = _incomingBuffer.substring(idx + 1);
      if (line == "ACK") {
        _hasViewer = true;
        _capture();
      } else if (line == "VIEWER_JOINED") {
        _hasViewer = true;
        _capture();
      } else if (line == "VIEWER_LEFT") {
        _hasViewer = false;
      } else if (line.startsWith("ERROR:")) {
        debugPrint("❌ [VIEWER] Relay veri kanalını reddetti: $line");
      }
    }
  }

  /// Yalnızca hâlâ geçerli olan soket koptuysa yeniden bağlanır.
  /// (Eski bir soketin kapanma olayı yeni bağlantıyı öldürmemeli.)
  void _handleSocketFailure(Socket failed) {
    failed.destroy();
    if (!identical(failed, _dataSocket)) return;
    _dataSocket = null;
    _hasViewer = false;
    _loopTimer?.cancel();
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_disposed) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(AppConstants.reconnectDelay, _initDataChannel);
  }

  // ---------------------------------------------------------------------------
  // Ses
  // ---------------------------------------------------------------------------
  void _pollAudio() {
    if (_disposed) return;
    if (!widget.isMicOpen) {
      _pendingAudio.clear();
      _pendingAudioBytes = 0;
      return;
    }
    final chunk = widget.engine.readAudio();
    if (chunk != null && chunk.sampleRate > 0 && chunk.channels > 0) {
      _pendingAudio.add(chunk);
      _pendingAudioBytes += chunk.pcm.length;
      // En fazla ~1 saniyelik ses biriktir; fazlasını eskiden başlayarak at
      final maxBytes = chunk.sampleRate * chunk.channels * 2;
      while (_pendingAudioBytes > maxBytes && _pendingAudio.isNotEmpty) {
        _pendingAudioBytes -= _pendingAudio.removeAt(0).pcm.length;
      }
    }
    _sendPendingAudio();
  }

  void _sendPendingAudio() {
    final socket = _dataSocket;
    // flush() sürerken sokete add() yapılamaz; kare gönderimi bitince tekrar denenir
    if (socket == null || _isDataSending || _pendingAudio.isEmpty) return;
    if (!_hasViewer) {
      _pendingAudio.clear();
      _pendingAudioBytes = 0;
      return;
    }
    try {
      for (final c in _pendingAudio) {
        socket.add(Packet.audioHeader(c.pcm.length, c.sampleRate, c.channels));
        socket.add(c.pcm);
      }
    } catch (e) {
      debugPrint("❌ Ses gönderme hatası: $e");
    }
    _pendingAudio.clear();
    _pendingAudioBytes = 0;
  }

  // ---------------------------------------------------------------------------
  // Görüntü
  // ---------------------------------------------------------------------------
  Future<void> _capture() async {
    if (_dataSocket == null || _disposed || _busy || _isDataSending || !_isolateReady) return;

    _busy = true;
    final wPtr = calloc<ffi.Int32>();
    final hPtr = calloc<ffi.Int32>();

    try {
      final rawPtr = widget.engine.getFramePixels?.call(wPtr, hPtr);
      final int w = wPtr.value;
      final int h = hPtr.value;

      if (rawPtr == null || rawPtr.address == 0 || w <= 0 || h <= 0) {
        widget.engine.initializeCapture?.call();
        return;
      }

      final Uint8List rawPixelsCopy = Uint8List.fromList(rawPtr.asTypedList(w * h * 4));

      final Uint8List jpegBytes = await _encodeViaIsolate({
        'width': w,
        'height': h,
        'bytes': rawPixelsCopy,
        'quality': _jpegQuality,
        'scale': _captureScale,
      });
      if (jpegBytes.isEmpty || _disposed) return;

      final socket = _dataSocket;
      if (socket == null) return;

      final int sentW = _captureScale < 1.0 ? (w * _captureScale).round() : w;
      final int sentH = _captureScale < 1.0 ? (h * _captureScale).round() : h;

      _sendPendingAudio();
      _isDataSending = true;
      socket.add(Packet.videoHeader(jpegBytes.length, sentW, sentH, DateTime.now().millisecondsSinceEpoch));
      socket.add(jpegBytes);
      await socket.flush().timeout(const Duration(seconds: 3));
    } on TimeoutException catch (e) {
      debugPrint("❌ Zaman aşımı: $e");
      final s = _dataSocket;
      if (s != null) _handleSocketFailure(s);
    } on SocketException catch (e) {
      debugPrint("❌ Soket koptu: $e");
      final s = _dataSocket;
      if (s != null) _handleSocketFailure(s);
    } catch (e) {
      debugPrint("❌ Kare gönderme hatası: $e");
    } finally {
      calloc.free(wPtr);
      calloc.free(hPtr);
      _busy = false;
      _isDataSending = false;
    }
    _sendPendingAudio();
  }

  @override
  void dispose() {
    _disposed = true;
    _loopTimer?.cancel();
    _audioTimer?.cancel();
    _reconnectTimer?.cancel();
    _dataSocket?.destroy();
    _dataSocket = null;
    _encoderIsolate?.kill(priority: Isolate.immediate);
    _mainReceivePort.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

void _encoderIsolateEntry(SendPort mainSendPort) {
  final ReceivePort isolateReceivePort = ReceivePort();
  mainSendPort.send(isolateReceivePort.sendPort);

  isolateReceivePort.listen((message) {
    try {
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

      mainSendPort.send(Uint8List.fromList(img.encodeJpg(image, quality: quality)));
    } catch (_) {
      // Hata durumunda boş cevap: ana taraf bu kareyi atlar
      mainSendPort.send(Uint8List(0));
    }
  });
}
