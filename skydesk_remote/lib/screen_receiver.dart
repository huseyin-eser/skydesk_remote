import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'constants.dart';
import 'native_bridge.dart';
import 'protocol.dart';

/// İzleyici tarafı: uzak ekranı gösterir, fare/klavye olaylarını gönderir,
/// gelen sesi çalar.
class ScreenReceiver extends StatefulWidget {
  final Socket socket;
  final String targetId;
  final String token;

  const ScreenReceiver({
    super.key,
    required this.socket,
    required this.targetId,
    required this.token,
  });

  @override
  State<ScreenReceiver> createState() => _ScreenReceiverState();
}

class _ScreenReceiverState extends State<ScreenReceiver> {
  static const int _maxControlLine = 4096;

  final SkyDeskEngine _engine = SkyDeskEngine();

  Socket? _dataSocket;
  Timer? _reconnectTimer;
  bool _disposed = false;
  ui.Image? _currentFrame;

  int _fpsCount = 0;
  int _currentFps = 0;
  Timer? _fpsTimer;

  final BytesBuilder _builder = BytesBuilder(copy: false);
  Uint8List _leftover = Uint8List(0);

  int _frameWidth = 0;
  int _frameHeight = 0;
  bool _isProcessing = false;

  final FocusNode _focusNode = FocusNode();
  bool _isLeftMouseDown = false;

  bool _remoteMicOn = false;
  String _remoteControlBuffer = "";
  bool _isEnding = false;

  @override
  void initState() {
    super.initState();
    _connectDataChannel();
    _startFpsCounter();
    _listenControlChannel();
  }

  void _listenControlChannel() {
    widget.socket.listen((data) {
      _remoteControlBuffer += latin1.decode(data);
      if (_remoteControlBuffer.length > _maxControlLine && !_remoteControlBuffer.contains('\n')) {
        _remoteControlBuffer = "";
        return;
      }
      int idx;
      while ((idx = _remoteControlBuffer.indexOf('\n')) != -1) {
        final line = _remoteControlBuffer.substring(0, idx).trim();
        _remoteControlBuffer = _remoteControlBuffer.substring(idx + 1);
        if (line.isEmpty) continue;

        if (line == "BROADCASTER_LEFT" || line == "STOP_STREAM") {
          _endSession(showMessage: "Yayıncı bağlantıyı sonlandırdı.");
        } else if (line.startsWith("ERROR:")) {
          _endSession(showMessage: _errorMessage(line.substring(6)));
        } else if (line.startsWith("MIC_STATE:")) {
          final val = line.split(':').last;
          if (mounted) setState(() => _remoteMicOn = val == "1");
        }
      }
    }, onDone: () {
      _endSession(showMessage: "Bağlantı kapandı.");
    }, onError: (_) {
      _endSession(showMessage: "Bağlantı hatası oluştu.");
    });
  }

  static String _errorMessage(String code) {
    switch (code) {
      case "AUTH_FAILED":
        return "Parola yanlış.";
      case "OFFLINE":
        return "Bu ID ile şu anda yayın yapan bir cihaz yok.";
      case "RATE_LIMITED":
        return "Çok fazla hatalı deneme. Lütfen birkaç dakika sonra tekrar deneyin.";
      default:
        return "Sunucu bağlantıyı reddetti ($code).";
    }
  }

  void _startFpsCounter() {
    _fpsTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (mounted) {
        setState(() {
          _currentFps = _fpsCount;
          _fpsCount = 0;
        });
      }
    });
  }

  Future<void> _connectDataChannel() async {
    if (_disposed) return;
    Socket socket;
    try {
      socket = await Socket.connect(AppConstants.serverIp, AppConstants.serverPort,
          timeout: const Duration(seconds: 10));
    } catch (e) {
      _scheduleReconnect();
      return;
    }
    if (_disposed) {
      socket.destroy();
      return;
    }

    socket.setOption(SocketOption.tcpNoDelay, true);
    _dataSocket = socket;
    _builder.clear();
    _leftover = Uint8List(0);

    socket.write("REG:${widget.targetId}_DATA:V:${widget.token}\n");

    socket.listen(
      (Uint8List chunk) {
        if (!identical(socket, _dataSocket)) return;
        _builder.add(chunk);
        _processBuffer();
      },
      onError: (_) => _handleDataFailure(socket),
      onDone: () => _handleDataFailure(socket),
      cancelOnError: true,
    );
  }

  /// Yalnızca hâlâ geçerli olan veri soketi koptuysa yeniden bağlanır.
  void _handleDataFailure(Socket failed) {
    failed.destroy();
    if (!identical(failed, _dataSocket)) return;
    _dataSocket = null;
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_disposed || _isEnding) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(AppConstants.reconnectDelay, _connectDataChannel);
  }

  void _sendAck() {
    try {
      _dataSocket?.write("ACK\n");
    } catch (_) {}
  }

  Future<void> _processBuffer() async {
    if (_isProcessing) return;
    _isProcessing = true;

    try {
      while (!_disposed) {
        if (_builder.length > 0) {
          final Uint8List newBytes = _builder.takeBytes();
          if (_leftover.isEmpty) {
            _leftover = newBytes;
          } else {
            final merged = Uint8List(_leftover.length + newBytes.length);
            merged.setRange(0, _leftover.length, _leftover);
            merged.setRange(_leftover.length, merged.length, newBytes);
            _leftover = merged;
          }
        }

        if (_leftover.length < Packet.headerSize) break;

        final header = ByteData.sublistView(_leftover, 0, Packet.headerSize);
        final int type = header.getUint8(0);
        final int size = header.getUint32(1, Endian.big);

        // Bilinmeyen bayt (ör. relay'in metin cevapları): bir bayt kaydırıp senkronu yeniden bul
        if ((type != Packet.typeVideo && type != Packet.typeAudio) ||
            size <= 0 ||
            size > AppConstants.maxBufferSize) {
          _leftover = _leftover.sublist(1);
          continue;
        }

        final int total = Packet.headerSize + size;
        if (_leftover.length < total) break;

        final Uint8List body = _leftover.sublist(Packet.headerSize, total);
        _leftover = _leftover.sublist(total);

        if (type == Packet.typeAudio) {
          final sampleRate = header.getUint32(5, Endian.big);
          final channels = header.getUint8(9);
          if (sampleRate > 0 && sampleRate <= 384000 && (channels == 1 || channels == 2) && body.length.isEven) {
            _engine.playAudio(body, sampleRate, channels);
          }
          continue;
        }

        // Arkada daha yeni bir kare hazırsa bunu atla (gecikmeyi düşür)
        if (_hasCompleteVideoFrame(_leftover)) {
          _sendAck();
          continue;
        }

        final int w = header.getUint16(5, Endian.big);
        final int h = header.getUint16(7, Endian.big);
        _frameWidth = w;
        _frameHeight = h;
        await _renderPixels(body);
      }
    } catch (e) {
      debugPrint("Buffer işleme hatası: $e");
    } finally {
      _isProcessing = false;
    }
  }

  bool _hasCompleteVideoFrame(Uint8List buffer) {
    if (buffer.length < Packet.headerSize) return false;
    final header = ByteData.sublistView(buffer, 0, Packet.headerSize);
    if (header.getUint8(0) != Packet.typeVideo) return false;
    final int size = header.getUint32(1, Endian.big);
    if (size <= 0 || size > AppConstants.maxBufferSize) return false;
    return buffer.length >= Packet.headerSize + size;
  }

  Future<void> _renderPixels(Uint8List jpegBytes) async {
    try {
      final ui.Codec codec = await ui.instantiateImageCodec(jpegBytes);
      final ui.FrameInfo frameInfo = await codec.getNextFrame();
      codec.dispose();
      final ui.Image frame = frameInfo.image;

      if (mounted) {
        setState(() {
          _currentFrame?.dispose();
          _currentFrame = frame;
          _fpsCount++;
        });
        _sendAck();
      } else {
        frame.dispose();
      }
    } catch (e) {
      debugPrint("JPEG decode hatası: $e");
      _sendAck();
    }
  }

  void _sendControl(String line) {
    try {
      widget.socket.write("$line\n");
    } catch (e) {
      debugPrint("Kontrol gönderme hatası: $e");
    }
  }

  void _requestDisconnect() {
    _sendControl("STOP_STREAM");
    _endSession();
  }

  void _requestMicToggle() {
    _sendControl("MIC_TOGGLE");
  }

  void _endSession({String? showMessage}) {
    if (_isEnding) return;
    _isEnding = true;
    _reconnectTimer?.cancel();
    if (mounted) {
      if (showMessage != null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(showMessage)));
      }
      Navigator.of(context).maybePop();
    }
  }

  Offset? _normalizePosition(Offset localPos, Size widgetSize) {
    if (_frameWidth <= 0 || _frameHeight <= 0) return null;
    if (widgetSize.width <= 0 || widgetSize.height <= 0) return null;

    final double imageAspect = _frameWidth / _frameHeight;
    final double widgetAspect = widgetSize.width / widgetSize.height;

    double renderWidth, renderHeight, offsetX, offsetY;

    if (widgetAspect > imageAspect) {
      renderHeight = widgetSize.height;
      renderWidth = renderHeight * imageAspect;
      offsetX = (widgetSize.width - renderWidth) / 2;
      offsetY = 0;
    } else {
      renderWidth = widgetSize.width;
      renderHeight = renderWidth / imageAspect;
      offsetX = 0;
      offsetY = (widgetSize.height - renderHeight) / 2;
    }

    final double relX = localPos.dx - offsetX;
    final double relY = localPos.dy - offsetY;

    if (relX < 0 || relY < 0 || relX > renderWidth || relY > renderHeight) {
      return null;
    }

    return Offset((relX / renderWidth).clamp(0.0, 1.0), (relY / renderHeight).clamp(0.0, 1.0));
  }

  // Hem tuş basılıyken (move) hem de serbest gezinirken (hover) çağrılır.
  void _handlePointerMove(Offset localPos, Size widgetSize) {
    final norm = _normalizePosition(localPos, widgetSize);
    if (norm == null) return;
    _sendControl(ControlCommand.mouseMove(norm.dx, norm.dy));
  }

  void _handlePointerDown(PointerDownEvent event, Size widgetSize) {
    _focusNode.requestFocus();
    final norm = _normalizePosition(event.localPosition, widgetSize);
    if (norm == null) return;

    _sendControl(ControlCommand.mouseMove(norm.dx, norm.dy));

    if (event.buttons == kSecondaryMouseButton) {
      _sendControl("M_RIGHT:0");
    } else {
      _isLeftMouseDown = true;
      _sendControl("M_DOWN:0");
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (_isLeftMouseDown) {
      _isLeftMouseDown = false;
      _sendControl("M_UP:0");
    }
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      double rawDelta = -event.scrollDelta.dy;
      if (rawDelta > 120) rawDelta = 120;
      if (rawDelta < -120) rawDelta = -120;
      final int wheelDelta = (rawDelta * 10).toInt();
      _sendControl("WHEEL:$wheelDelta");
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final commands = KeyboardMapper.toCommands(event);
    for (final c in commands) {
      _sendControl(c);
    }
    // Uzak oturumdayken yerel kısayolların (Tab ile odak değişimi vb.) tetiklenmemesi için tüketilir
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    _disposed = true;
    _isEnding = true;
    _fpsTimer?.cancel();
    _reconnectTimer?.cancel();
    _currentFrame?.dispose();
    _dataSocket?.destroy();
    _dataSocket = null;
    _engine.stopAudioPlayback?.call();
    _focusNode.dispose();
    widget.socket.destroy();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final widgetSize = Size(constraints.maxWidth, constraints.maxHeight);

          return Focus(
            focusNode: _focusNode,
            autofocus: true,
            onKeyEvent: _handleKeyEvent,
            child: Listener(
              onPointerDown: (e) => _handlePointerDown(e, widgetSize),
              onPointerMove: (e) => _handlePointerMove(e.localPosition, widgetSize),
              onPointerHover: (e) => _handlePointerMove(e.localPosition, widgetSize),
              onPointerUp: _handlePointerUp,
              onPointerSignal: _handlePointerSignal,
              behavior: HitTestBehavior.opaque,
              child: Stack(
                children: [
                  Positioned.fill(
                    child: _currentFrame != null
                        ? RawImage(
                            image: _currentFrame,
                            fit: BoxFit.contain,
                            filterQuality: FilterQuality.low,
                          )
                        : const Center(
                            child: CircularProgressIndicator(color: Colors.white),
                          ),
                  ),
                  Positioned(
                    top: 20,
                    right: 20,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.7),
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        "$_currentFps FPS",
                        style: const TextStyle(color: Colors.greenAccent, fontWeight: FontWeight.bold),
                      ),
                    ),
                  ),
                  Positioned(
                    bottom: 20,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.75),
                          borderRadius: BorderRadius.circular(30),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _receiverControlButton(
                              icon: _remoteMicOn ? Icons.mic : Icons.mic_off,
                              color: _remoteMicOn ? Colors.blue : Colors.grey,
                              tooltip: _remoteMicOn ? "Sesi Kapat" : "Sesi Aç",
                              onPressed: _requestMicToggle,
                            ),
                            const SizedBox(width: 20),
                            _receiverControlButton(
                              icon: Icons.call_end,
                              color: Colors.red,
                              tooltip: "Bağlantıyı Kes",
                              onPressed: _requestDisconnect,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _receiverControlButton({
    required IconData icon,
    required Color color,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      child: ElevatedButton(
        onPressed: onPressed,
        style: ElevatedButton.styleFrom(
          backgroundColor: color,
          foregroundColor: Colors.white,
          shape: const CircleBorder(),
          padding: const EdgeInsets.all(16),
          elevation: 6,
        ),
        child: Icon(icon, size: 24),
      ),
    );
  }
}