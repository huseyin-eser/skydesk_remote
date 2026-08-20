import 'dart:ffi' as ffi;
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'secure_clipboard.dart';

// Native Fonksiyon İmzaları (C++ Tarafı)
typedef InitializeNative = ffi.Int32 Function();
typedef GetPixelsNative = ffi.Pointer<ffi.Uint8> Function(ffi.Pointer<ffi.Int32> width, ffi.Pointer<ffi.Int32> height);
 
typedef MouseMoveNative = ffi.Void Function(ffi.Double x, ffi.Double y);
typedef LeftClickNative = ffi.Void Function();
typedef SendKeyPressNative = ffi.Void Function(ffi.Int32 keyId);
typedef RightClickNative = ffi.Void Function();
typedef SetQualityScaleNative = ffi.Void Function(ffi.Double scale);
typedef LeftMouseDownNative = ffi.Void Function();
typedef LeftMouseUpNative = ffi.Void Function();
typedef MouseScrollNative = ffi.Void Function(ffi.Int32 delta);
typedef SetClipboardTextNative = ffi.Void Function(ffi.Pointer<Utf8> text);
typedef InitializeAudioNative = ffi.Int32 Function();
typedef GetAudioFrameNative = ffi.Pointer<ffi.Uint8> Function(ffi.Pointer<ffi.Int32> outSize, ffi.Pointer<ffi.Int32> outFrames);
typedef ReleaseAudioNative = ffi.Void Function(ffi.Int32 frames);
typedef StopAudioNative = ffi.Void Function(); // ✅ YENİ: C++ StopAudioCapture İmzası
 
// Dart Fonksiyon İmzaları (Flutter Tarafı)
typedef InitializeDart = int Function();
typedef GetPixelsDart = ffi.Pointer<ffi.Uint8> Function(ffi.Pointer<ffi.Int32> width, ffi.Pointer<ffi.Int32> height);
typedef MouseMoveDart = void Function(double x, double y);
typedef LeftClickDart = void Function();
typedef SendKeyPressDart = void Function(int keyId);
typedef RightClickDart = void Function();
typedef SetQualityScaleDart = void Function(double scale);
typedef LeftMouseDownDart = void Function();
typedef LeftMouseUpDart = void Function();
typedef MouseScrollDart = void Function(int delta);
typedef SetClipboardTextDart = void Function(ffi.Pointer<Utf8> text);
typedef InitializeAudioDart = int Function();
typedef GetAudioFrameDart = ffi.Pointer<ffi.Uint8> Function(ffi.Pointer<ffi.Int32> outSize, ffi.Pointer<ffi.Int32> outFrames);
typedef ReleaseAudioDart = void Function(int frames);
typedef StopAudioDart = void Function(); // ✅ YENİ: Dart StopAudioCapture İmzası

class SkyDeskEngine {
  // Singleton Yapısı
  static final SkyDeskEngine _instance = SkyDeskEngine._internal();
  factory SkyDeskEngine() => _instance;

  ffi.DynamicLibrary? _lib;

  InitializeDart? initializeCapture;
  GetPixelsDart? getFramePixels;
  MouseMoveDart? moveMouse;
  LeftClickDart? leftClick;
  SendKeyPressDart? sendKeyPress;
  RightClickDart? rightClick;
  SetQualityScaleDart? setQualityScale;
  LeftMouseDownDart? leftMouseDown;
  LeftMouseUpDart? leftMouseUp;
  MouseScrollDart? mouseScroll;
  SetClipboardTextDart? _setClipboardText;
  InitializeAudioDart? initializeAudioCapture;
  GetAudioFrameDart? getAudioFrame;
  ReleaseAudioDart? releaseAudioBuffer;
  StopAudioDart? stopAudioCapture; // ✅ YENİ: stopAudioCapture Değişkeni Tanımlandı!

  SkyDeskEngine._internal() {
    _loadLibrary();
  }

  void _loadLibrary() {
    try {
      final String appDir = Directory.current.path;
      String dllPath = path.join(appDir, 'skydesk_engine.dll');

      if (!File(dllPath).existsSync()) {
        final String exeDir = path.dirname(Platform.resolvedExecutable);
        dllPath = path.join(exeDir, 'skydesk_engine.dll');
      }

      debugPrint("🔍 SKYDESK DLL Aranıyor: $dllPath");

      if (!File(dllPath).existsSync()) {
        throw Exception("DLL dosyası iki konumda da bulunamadı.");
      }

      _lib = ffi.DynamicLibrary.open(dllPath);
      debugPrint("Native Bridge: DLL dosyası başarıyla bağlandı.");

      // Fonksiyonların DLL üzerinden eşleştirilmesi (Lookup)
      initializeCapture = _lib!.lookupFunction<InitializeNative, InitializeDart>("InitializeCapture");
      getFramePixels = _lib!.lookupFunction<GetPixelsNative, GetPixelsDart>("GetFramePixels");
      moveMouse = _lib!.lookupFunction<MouseMoveNative, MouseMoveDart>("MoveMouse");
      leftClick = _lib!.lookupFunction<LeftClickNative, LeftClickDart>("LeftClick");
      sendKeyPress = _lib!.lookupFunction<SendKeyPressNative, SendKeyPressDart>("SendKeyPress");
      rightClick = _lib!.lookupFunction<RightClickNative, RightClickDart>("RightClick");
      setQualityScale = _lib!.lookupFunction<SetQualityScaleNative, SetQualityScaleDart>("SetQualityScale");
      leftMouseDown = _lib!.lookupFunction<LeftMouseDownNative, LeftMouseDownDart>("LeftMouseDown");
      leftMouseUp = _lib!.lookupFunction<LeftMouseUpNative, LeftMouseUpDart>("LeftMouseUp");
      mouseScroll = _lib!.lookupFunction<MouseScrollNative, MouseScrollDart>("MouseScroll");
      _setClipboardText = _lib!.lookupFunction<SetClipboardTextNative, SetClipboardTextDart>("SetClipboardText");
      initializeAudioCapture = _lib!.lookupFunction<InitializeAudioNative, InitializeAudioDart>("InitializeAudioCapture");
      getAudioFrame = _lib!.lookupFunction<GetAudioFrameNative, GetAudioFrameDart>("GetAudioFrame");
      releaseAudioBuffer = _lib!.lookupFunction<ReleaseAudioNative, ReleaseAudioDart>("ReleaseAudioBuffer");
      
      // ✅ YENİ: C++ tarafındaki StopAudioCapture fonksiyonunu Dart tarafına bağlıyoruz
      stopAudioCapture = _lib!.lookupFunction<StopAudioNative, StopAudioDart>("StopAudioCapture");

    } catch (e) {
      debugPrint("Kritik Hata: DLL yüklenemedi! Hata ayrıntısı: $e");
      _lib = null;
    }
  }

  bool get isReady => _lib != null && initializeCapture != null;

  // --- NATIVE MOTOR KONTROL METODLARI ---
  void triggerLeftClick() => leftClick?.call();
  void triggerRightClick() => rightClick?.call();
  void triggerLeftMouseDown() => leftMouseDown?.call();
  void triggerLeftMouseUp() => leftMouseUp?.call();
  void triggerMouseMove(double x, double y) => moveMouse?.call(x, y);
  void triggerMouseScroll(int delta) => mouseScroll?.call(delta);
  void triggerKeyPress(int keyId) => sendKeyPress?.call(keyId);
  void triggerSetQualityScale(double scale) => setQualityScale?.call(scale);
  void triggerStopAudioCapture() => stopAudioCapture?.call(); // ✅ YENİ: Ses kapatma tetikleyici

  void setClipboardText(String text) {
    if (_setClipboardText != null) {
      if (text.trim().isEmpty) text = " ";
      final encryptedText = SecureClipboard.encryptText(text);
      final ptr = encryptedText.toNativeUtf8();
      try {
        _setClipboardText!(ptr);
      } finally {
        calloc.free(ptr);
      }
    }
  }
}