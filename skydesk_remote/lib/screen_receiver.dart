import 'dart:io';
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';
import 'constants.dart';

class ScreenReceiver extends StatefulWidget {
  final Socket socket;
  final String targetId;

  const ScreenReceiver({
    super.key,
    required this.socket,
    required this.targetId,
  });

  @override
  State<ScreenReceiver> createState() => _ScreenReceiverState();
}

class _ScreenReceiverState extends State<ScreenReceiver> {
  Socket? _dataSocket;
  ui.Image? _currentFrame;

  int _fpsCount = 0;
  int _currentFps = 0;
  Timer? _fpsTimer;

  final BytesBuilder _builder = BytesBuilder(copy: false);
  Uint8List _leftover = Uint8List(0);

  int _frameWidth = 0;
  int _frameHeight = 0;
  bool _isProcessing = false;
  int _lastCaptureTimestamp = 0;

  final FocusNode _focusNode = FocusNode();
  bool _isLeftMouseDown = false;

  bool _remoteMicOn = false;
  String _remoteControlBuffer = "";
  bool _isEnding = false;

  @override
  void initState() {
    super.initState();
    debugPrint("🚀 [RECEIVER] ScreenReceiver başlatıldı. Target ID: ${widget.targetId}");
    _connectDataChannel();
    _startFpsCounter();
    _listenControlChannel();
  }

  void _listenControlChannel() {
    widget.socket.listen((data) {
      _remoteControlBuffer += utf8Decode(data);
      int idx;
      while ((idx = _remoteControlBuffer.indexOf('\n')) != -1) {
        final line = _remoteControlBuffer.substring(0, idx).trim();
        _remoteControlBuffer = _remoteControlBuffer.substring(idx + 1);
        if (line.isEmpty) continue;

        if (line == "BROADCASTER_LEFT" || line == "STOP_STREAM") {
          _endSession(showMessage: "Yayıncı bağlantıyı sonlandırdı.");
        } else if (line.startsWith("MIC_STATE:")) {
          final val = line.split(':').last;
          if (mounted) {
            setState(() => _remoteMicOn = val == "1");
          }
        }
      }
    }, onDone: () {
      _endSession(showMessage: "Bağlantı kapandı.");
    }, onError: (_) {
      _endSession(showMessage: "Bağlantı hatası oluştu.");
    });
  }

  String utf8Decode(Uint8List data) {
    try {
      return String.fromCharCodes(data);
    } catch (_) {
      return "";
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

  void _connectDataChannel() async {
    try {
      _dataSocket = await Socket.connect(AppConstants.serverIp, AppConstants.serverPort);
      _dataSocket!.setOption(SocketOption.tcpNoDelay, true);

      String regCommand = "REG:${widget.targetId}_DATA:V\n";
      _dataSocket!.write(regCommand);
      await _dataSocket!.flush();

      _dataSocket!.listen(
        (Uint8List chunk) {
          _handleIncomingChunk(chunk);
        },
        onError: (e) => _reconnect(),
        onDone: () => _reconnect(),
      );
    } catch (e) {
      Future.delayed(AppConstants.reconnectDelay, _connectDataChannel);
    }
  }

  void _handleIncomingChunk(Uint8List chunk) {
    _builder.add(chunk);
    _processBuffer();
  }

  Future<void> _processBuffer() async {
    if (_isProcessing) return;
    _isProcessing = true;

    try {
      while (true) {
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

        if (_leftover.length < 17) break;

        final byteData = ByteData.sublistView(_leftover, 0, 17);
        final int type = byteData.getUint8(0);

        if (type != 2) {
          _leftover = _leftover.sublist(1);
          continue;
        }

        final int frameSize = byteData.getUint32(1, Endian.big);
        final int w = byteData.getUint16(5, Endian.big);
        final int h = byteData.getUint16(7, Endian.big);
        final int ts = byteData.getInt64(9, Endian.big);

        if (frameSize <= 0 || frameSize > AppConstants.maxBufferSize) {
          _leftover = _leftover.sublist(1);
          continue;
        }

        final int totalFrameLen = 17 + frameSize;
        if (_leftover.length < totalFrameLen) break;

        final Uint8List pixelData = _leftover.sublist(17, totalFrameLen);
        _leftover = _leftover.sublist(totalFrameLen);

        if (_peekHasCompleteFrame(_leftover)) {
          _dataSocket?.write("ACK\n");
          continue;
        }

        _frameWidth = w;
        _frameHeight = h;
        await _renderPixels(pixelData, w, h, ts);
      }
    } catch (e) {
      debugPrint("Buffer işleme hatası: $e");
    } finally {
      _isProcessing = false;
    }
  }

  bool _peekHasCompleteFrame(Uint8List buffer) {
    if (buffer.length < 17) return false;
    final byteData = ByteData.sublistView(buffer, 0, 17);
    final int type = byteData.getUint8(0);
    if (type != 2) return false;
    final int frameSize = byteData.getUint32(1, Endian.big);
    if (frameSize <= 0 || frameSize > AppConstants.maxBufferSize) return false;
    return buffer.length >= 17 + frameSize;
  }

  Future<void> _renderPixels(Uint8List jpegBytes, int width, int height, int captureTimestamp) async {
    final sw = Stopwatch()..start();
    try {
      final ui.Codec codec = await ui.instantiateImageCodec(jpegBytes);
      final ui.FrameInfo frameInfo = await codec.getNextFrame();
      final ui.Image frame = frameInfo.image;

      if (mounted) {
        setState(() {
          _currentFrame?.dispose();
          _currentFrame = frame;
          _fpsCount++;
        });
        _dataSocket?.write("ACK\n");
        sw.stop();

        final int endToEndLatency = DateTime.now().millisecondsSinceEpoch - captureTimestamp;
        debugPrint("🖼️ [${DateTime.now().toIso8601String()}] Decode=${sw.elapsedMilliseconds}ms | 🌐 GECİKME=${endToEndLatency}ms");
      } else {
        frame.dispose();
      }
    } catch (e) {
      debugPrint("JPEG decode hatası: $e");
      _dataSocket?.write("ACK\n");
    }
  }

  void _reconnect() {
    _dataSocket?.destroy();
    if (mounted) {
      Future.delayed(AppConstants.reconnectDelay, _connectDataChannel);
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

    final double normX = (relX / renderWidth).clamp(0.0, 1.0);
    final double normY = (relY / renderHeight).clamp(0.0, 1.0);
    return Offset(normX, normY);
  }

  void _handlePointerMove(Offset localPos, Size widgetSize) {
    final norm = _normalizePosition(localPos, widgetSize);
    if (norm == null) return;
    _sendControl("M_MOVE:${norm.dx.toStringAsFixed(5)}:${norm.dy.toStringAsFixed(5)}");
  }

  void _handlePointerDown(PointerDownEvent event, Size widgetSize) {
    _focusNode.requestFocus();
    final norm = _normalizePosition(event.localPosition, widgetSize);
    if (norm == null) return;

    _sendControl("M_MOVE:${norm.dx.toStringAsFixed(5)}:${norm.dy.toStringAsFixed(5)}");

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

  static final Map<LogicalKeyboardKey, int> _controlKeyMap = {
    LogicalKeyboardKey.backspace: 8,
    LogicalKeyboardKey.tab: 9,
    LogicalKeyboardKey.enter: 13,
    LogicalKeyboardKey.escape: 27,
    LogicalKeyboardKey.arrowLeft: 37,
    LogicalKeyboardKey.arrowUp: 38,
    LogicalKeyboardKey.arrowRight: 39,
    LogicalKeyboardKey.arrowDown: 40,
    LogicalKeyboardKey.delete: 46,
    LogicalKeyboardKey.home: 36,
    LogicalKeyboardKey.end: 35,
    LogicalKeyboardKey.pageUp: 33,
    LogicalKeyboardKey.pageDown: 34,
  };

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.handled;

    final vk = _controlKeyMap[event.logicalKey];
    if (vk != null) {
      _sendControl("KEY:$vk");
      return KeyEventResult.handled;
    }

    final char = event.character;
    if (char != null && char.isNotEmpty) {
      final code = char.codeUnitAt(0);
      _sendControl("KEY:$code");
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _fpsTimer?.cancel();
    _currentFrame?.dispose();
    _dataSocket?.destroy();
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