import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;

// Native Fonksiyon İmzaları (C++ Tarafı)
typedef _IntNoArgNative = ffi.Int32 Function();
typedef _VoidNoArgNative = ffi.Void Function();
typedef _GetPixelsNative = ffi.Pointer<ffi.Uint8> Function(ffi.Pointer<ffi.Int32> width, ffi.Pointer<ffi.Int32> height);
typedef _MouseMoveNative = ffi.Void Function(ffi.Double x, ffi.Double y);
typedef _SendKeyNative = ffi.Void Function(ffi.Int32 vk, ffi.Int32 modifiers);
typedef _SendUnicodeCharNative = ffi.Void Function(ffi.Int32 codePoint);
typedef _SetQualityScaleNative = ffi.Void Function(ffi.Double scale);
typedef _MouseScrollNative = ffi.Void Function(ffi.Int32 delta);
typedef _SetClipboardTextNative = ffi.Void Function(ffi.Pointer<Utf8> text);
typedef _ReadAudioNative = ffi.Pointer<ffi.Int16> Function(
    ffi.Pointer<ffi.Int32> outBytes, ffi.Pointer<ffi.Int32> outSampleRate, ffi.Pointer<ffi.Int32> outChannels);
typedef _PlayAudioNative = ffi.Int32 Function(
    ffi.Pointer<ffi.Int16> data, ffi.Int32 bytes, ffi.Int32 sampleRate, ffi.Int32 channels);

// Dart Fonksiyon İmzaları (Flutter Tarafı)
typedef InitializeDart = int Function();
typedef VoidDart = void Function();
typedef GetPixelsDart = ffi.Pointer<ffi.Uint8> Function(ffi.Pointer<ffi.Int32> width, ffi.Pointer<ffi.Int32> height);
typedef MouseMoveDart = void Function(double x, double y);
typedef SendKeyDart = void Function(int vk, int modifiers);
typedef SendUnicodeCharDart = void Function(int codePoint);
typedef SetQualityScaleDart = void Function(double scale);
typedef MouseScrollDart = void Function(int delta);
typedef _SetClipboardTextDart = void Function(ffi.Pointer<Utf8> text);
typedef _ReadAudioDart = ffi.Pointer<ffi.Int16> Function(
    ffi.Pointer<ffi.Int32> outBytes, ffi.Pointer<ffi.Int32> outSampleRate, ffi.Pointer<ffi.Int32> outChannels);
typedef _PlayAudioDart = int Function(ffi.Pointer<ffi.Int16> data, int bytes, int sampleRate, int channels);

/// Yerel motordan okunan bir ses parçası (16-bit PCM, little-endian).
class AudioChunk {
  final Uint8List pcm;
  final int sampleRate;
  final int channels;
  const AudioChunk(this.pcm, this.sampleRate, this.channels);
}

/// Klavye değiştirici bitleri (C++ SendKey ile aynı).
class KeyModifiers {
  static const int ctrl = 1;
  static const int shift = 2;
  static const int alt = 4;
  static const int win = 8;
}

class SkyDeskEngine {
  // Singleton Yapısı
  static final SkyDeskEngine _instance = SkyDeskEngine._internal();
  factory SkyDeskEngine() => _instance;

  ffi.DynamicLibrary? _lib;

  InitializeDart? initializeCapture;
  GetPixelsDart? getFramePixels;
  MouseMoveDart? moveMouse;
  VoidDart? leftClick;
  VoidDart? rightClick;
  VoidDart? leftMouseDown;
  VoidDart? leftMouseUp;
  MouseScrollDart? mouseScroll;
  SendKeyDart? sendKey;
  SendUnicodeCharDart? sendUnicodeChar;
  SetQualityScaleDart? setQualityScale;
  InitializeDart? initializeAudioCapture;
  VoidDart? stopAudioCapture;
  VoidDart? stopAudioPlayback;
  _SetClipboardTextDart? _setClipboardText;
  _ReadAudioDart? _readAudioPcm16;
  _PlayAudioDart? _playAudioPcm16;

  SkyDeskEngine._internal() {
    _loadLibrary();
  }

  void _loadLibrary() {
    try {
      // DLL yalnızca uygulamanın kendi klasöründen yüklenir. Çalışma dizininden
      // yüklemek, oraya bırakılmış sahte bir DLL'in çalıştırılmasına yol açabilir.
      final String exeDir = path.dirname(Platform.resolvedExecutable);
      final String dllPath = path.join(exeDir, 'skydesk_engine.dll');

      if (!File(dllPath).existsSync()) {
        throw Exception("DLL bulunamadı: $dllPath");
      }

      final lib = ffi.DynamicLibrary.open(dllPath);
      _lib = lib;

      initializeCapture = lib.lookupFunction<_IntNoArgNative, InitializeDart>("InitializeCapture");
      getFramePixels = lib.lookupFunction<_GetPixelsNative, GetPixelsDart>("GetFramePixels");
      moveMouse = lib.lookupFunction<_MouseMoveNative, MouseMoveDart>("MoveMouse");
      leftClick = lib.lookupFunction<_VoidNoArgNative, VoidDart>("LeftClick");
      rightClick = lib.lookupFunction<_VoidNoArgNative, VoidDart>("RightClick");
      leftMouseDown = lib.lookupFunction<_VoidNoArgNative, VoidDart>("LeftMouseDown");
      leftMouseUp = lib.lookupFunction<_VoidNoArgNative, VoidDart>("LeftMouseUp");
      mouseScroll = lib.lookupFunction<_MouseScrollNative, MouseScrollDart>("MouseScroll");
      sendKey = lib.lookupFunction<_SendKeyNative, SendKeyDart>("SendKey");
      sendUnicodeChar = lib.lookupFunction<_SendUnicodeCharNative, SendUnicodeCharDart>("SendUnicodeChar");
      setQualityScale = lib.lookupFunction<_SetQualityScaleNative, SetQualityScaleDart>("SetQualityScale");
      _setClipboardText = lib.lookupFunction<_SetClipboardTextNative, _SetClipboardTextDart>("SetClipboardText");
      initializeAudioCapture = lib.lookupFunction<_IntNoArgNative, InitializeDart>("InitializeAudioCapture");
      stopAudioCapture = lib.lookupFunction<_VoidNoArgNative, VoidDart>("StopAudioCapture");
      _readAudioPcm16 = lib.lookupFunction<_ReadAudioNative, _ReadAudioDart>("ReadAudioPcm16");
      _playAudioPcm16 = lib.lookupFunction<_PlayAudioNative, _PlayAudioDart>("PlayAudioPcm16");
      stopAudioPlayback = lib.lookupFunction<_VoidNoArgNative, VoidDart>("StopAudioPlayback");
      debugPrint("Native Bridge: DLL yüklendi ($dllPath)");
    } catch (e) {
      debugPrint("Kritik Hata: DLL yüklenemedi! $e");
      _lib = null;
    }
  }

  bool get isReady => _lib != null && initializeCapture != null;

  void triggerStopAudioCapture() => stopAudioCapture?.call();

  /// Sistem sesi yakalamayı başlatır. Başarılıysa true.
  bool startAudioCapture() => (initializeAudioCapture?.call() ?? -1) == 0;

  void setClipboardText(String text) {
    final fn = _setClipboardText;
    if (fn == null) return;
    final ptr = text.toNativeUtf8();
    try {
      fn(ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  /// Bekleyen sistem sesini 16-bit PCM olarak okur. Veri yoksa null.
  AudioChunk? readAudio() {
    final fn = _readAudioPcm16;
    if (fn == null) return null;
    final bytesPtr = calloc<ffi.Int32>();
    final ratePtr = calloc<ffi.Int32>();
    final chPtr = calloc<ffi.Int32>();
    try {
      final ptr = fn(bytesPtr, ratePtr, chPtr);
      final bytes = bytesPtr.value;
      if (ptr.address == 0 || bytes <= 0) return null;
      final pcm = Uint8List.fromList(ptr.cast<ffi.Uint8>().asTypedList(bytes));
      return AudioChunk(pcm, ratePtr.value, chPtr.value);
    } finally {
      calloc.free(bytesPtr);
      calloc.free(ratePtr);
      calloc.free(chPtr);
    }
  }

  /// Alınan 16-bit PCM sesi hoparlörden çalar.
  void playAudio(Uint8List pcm, int sampleRate, int channels) {
    final fn = _playAudioPcm16;
    if (fn == null || pcm.isEmpty) return;
    final ptr = calloc<ffi.Uint8>(pcm.length);
    try {
      ptr.asTypedList(pcm.length).setAll(0, pcm);
      fn(ptr.cast<ffi.Int16>(), pcm.length, sampleRate, channels);
    } finally {
      calloc.free(ptr);
    }
  }
}
