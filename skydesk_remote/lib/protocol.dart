import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'native_bridge.dart';

/// Veri kanalı paket biçimi (17 bayt başlık + gövde):
///   [0]      tip (2 = JPEG kare, 3 = PCM ses)
///   [1..4]   gövde uzunluğu (uint32, big-endian)
///   Kare:  [5..6] genişlik, [7..8] yükseklik (uint16), [9..16] zaman damgası (int64)
///   Ses:   [5..8] örnekleme hızı (uint32), [9] kanal sayısı, [10..16] boş
class Packet {
  static const int headerSize = 17;
  static const int typeVideo = 2;
  static const int typeAudio = 3;

  static Uint8List videoHeader(int bodyLength, int width, int height, int timestampMs) {
    final h = ByteData(headerSize);
    h.setUint8(0, typeVideo);
    h.setUint32(1, bodyLength, Endian.big);
    h.setUint16(5, width, Endian.big);
    h.setUint16(7, height, Endian.big);
    h.setInt64(9, timestampMs, Endian.big);
    return h.buffer.asUint8List();
  }

  static Uint8List audioHeader(int bodyLength, int sampleRate, int channels) {
    final h = ByteData(headerSize);
    h.setUint8(0, typeAudio);
    h.setUint32(1, bodyLength, Endian.big);
    h.setUint32(5, sampleRate, Endian.big);
    h.setUint8(9, channels);
    return h.buffer.asUint8List();
  }
}

/// İzleyiciden yayıncıya giden kontrol komutları.
class ControlCommand {
  static String mouseMove(double x, double y) => "M_MOVE:${x.toStringAsFixed(5)}:${y.toStringAsFixed(5)}";
  static String key(int vk, int modifiers) => "KEY:$vk:$modifiers";
  static String char(int codePoint) => "CHAR:$codePoint";

  /// Yayıncı tarafında bir kontrol satırını yerel motora uygular.
  /// Bilinen bir komutsa true döner.
  static bool execute(SkyDeskEngine engine, String line) {
    final firstColon = line.indexOf(':');
    final command = firstColon == -1 ? line : line.substring(0, firstColon);
    final parts = firstColon == -1 ? const <String>[] : line.substring(firstColon + 1).split(':');

    switch (command) {
      case "M_MOVE":
        if (parts.length >= 2) {
          final x = double.tryParse(parts[0]);
          final y = double.tryParse(parts[1]);
          if (x != null && y != null && x.isFinite && y.isFinite) {
            engine.moveMouse?.call(x.clamp(0.0, 1.0), y.clamp(0.0, 1.0));
          }
        }
        return true;
      case "M_DOWN":
        engine.leftMouseDown?.call();
        return true;
      case "M_UP":
        engine.leftMouseUp?.call();
        return true;
      case "M_RIGHT":
        engine.rightClick?.call();
        return true;
      case "WHEEL":
        final delta = parts.isNotEmpty ? int.tryParse(parts[0]) : null;
        if (delta != null) engine.mouseScroll?.call(delta.clamp(-1200, 1200));
        return true;
      case "KEY":
        final vk = parts.isNotEmpty ? int.tryParse(parts[0]) : null;
        final mods = parts.length >= 2 ? (int.tryParse(parts[1]) ?? 0) : 0;
        if (vk != null && vk > 0 && vk <= 0xFE) {
          engine.sendKey?.call(vk, mods & 0xF);
        }
        return true;
      case "CHAR":
        final cp = parts.isNotEmpty ? int.tryParse(parts[0]) : null;
        if (cp != null && cp >= 0x20 && cp <= 0x10FFFF && cp != 0x7F) {
          engine.sendUnicodeChar?.call(cp);
        }
        return true;
    }
    return false;
  }
}

/// İzleyici tarafında klavye olaylarını kontrol komutlarına çevirir.
class KeyboardMapper {
  // Windows sanal tuş kodları
  static final Map<LogicalKeyboardKey, int> _vkMap = {
    LogicalKeyboardKey.backspace: 0x08,
    LogicalKeyboardKey.tab: 0x09,
    LogicalKeyboardKey.enter: 0x0D,
    LogicalKeyboardKey.numpadEnter: 0x0D,
    LogicalKeyboardKey.escape: 0x1B,
    LogicalKeyboardKey.pageUp: 0x21,
    LogicalKeyboardKey.pageDown: 0x22,
    LogicalKeyboardKey.end: 0x23,
    LogicalKeyboardKey.home: 0x24,
    LogicalKeyboardKey.arrowLeft: 0x25,
    LogicalKeyboardKey.arrowUp: 0x26,
    LogicalKeyboardKey.arrowRight: 0x27,
    LogicalKeyboardKey.arrowDown: 0x28,
    LogicalKeyboardKey.insert: 0x2D,
    LogicalKeyboardKey.delete: 0x2E,
    LogicalKeyboardKey.f1: 0x70,
    LogicalKeyboardKey.f2: 0x71,
    LogicalKeyboardKey.f3: 0x72,
    LogicalKeyboardKey.f4: 0x73,
    LogicalKeyboardKey.f5: 0x74,
    LogicalKeyboardKey.f6: 0x75,
    LogicalKeyboardKey.f7: 0x76,
    LogicalKeyboardKey.f8: 0x77,
    LogicalKeyboardKey.f9: 0x78,
    LogicalKeyboardKey.f10: 0x79,
    LogicalKeyboardKey.f11: 0x7A,
    LogicalKeyboardKey.f12: 0x7B,
  };

  static final Set<LogicalKeyboardKey> _modifierKeys = {
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
    LogicalKeyboardKey.capsLock,
  };

  static bool _isPrintable(String? s) {
    if (s == null || s.isEmpty) return false;
    for (final r in s.runes) {
      if (r < 0x20 || r == 0x7F) return false;
    }
    return true;
  }

  /// Tuşa karşılık gelen VK kodu (harf, rakam veya kontrol tuşu).
  static int? _vkFor(KeyEvent event) {
    final mapped = _vkMap[event.logicalKey];
    if (mapped != null) return mapped;

    final label = event.logicalKey.keyLabel;
    if (label.length == 1) {
      final c = label.toUpperCase().codeUnitAt(0);
      if ((c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39)) return c;
    }
    // Fiziksel tuştan harf/rakam (klavye düzeninden bağımsız kısayollar için)
    final p = event.physicalKey;
    final letterKeys = [
      PhysicalKeyboardKey.keyA, PhysicalKeyboardKey.keyB, PhysicalKeyboardKey.keyC, PhysicalKeyboardKey.keyD,
      PhysicalKeyboardKey.keyE, PhysicalKeyboardKey.keyF, PhysicalKeyboardKey.keyG, PhysicalKeyboardKey.keyH,
      PhysicalKeyboardKey.keyI, PhysicalKeyboardKey.keyJ, PhysicalKeyboardKey.keyK, PhysicalKeyboardKey.keyL,
      PhysicalKeyboardKey.keyM, PhysicalKeyboardKey.keyN, PhysicalKeyboardKey.keyO, PhysicalKeyboardKey.keyP,
      PhysicalKeyboardKey.keyQ, PhysicalKeyboardKey.keyR, PhysicalKeyboardKey.keyS, PhysicalKeyboardKey.keyT,
      PhysicalKeyboardKey.keyU, PhysicalKeyboardKey.keyV, PhysicalKeyboardKey.keyW, PhysicalKeyboardKey.keyX,
      PhysicalKeyboardKey.keyY, PhysicalKeyboardKey.keyZ,
    ];
    final idx = letterKeys.indexOf(p);
    if (idx != -1) return 0x41 + idx;
    return null;
  }

  /// Bir klavye olayını gönderilecek komut satırlarına çevirir.
  /// Boş liste: olay iletilmez.
  static List<String> toCommands(KeyEvent event) {
    if (event is KeyUpEvent) return const [];
    if (_modifierKeys.contains(event.logicalKey)) return const [];

    final kb = HardwareKeyboard.instance;
    final ctrl = kb.isControlPressed;
    final alt = kb.isAltPressed;
    final meta = kb.isMetaPressed;
    final shift = kb.isShiftPressed;
    final char = event.character;

    // AltGr (Ctrl+Alt) ile üretilen karakterler (ör. Türkçe klavyede @, €) metin olarak gönderilir
    final isAltGrText = ctrl && alt && !meta && _isPrintable(char);

    final vkControl = _vkMap[event.logicalKey];
    if ((ctrl || alt || meta) && !isAltGrText) {
      final vk = _vkFor(event);
      if (vk == null) return const [];
      int mods = 0;
      if (ctrl) mods |= KeyModifiers.ctrl;
      if (shift) mods |= KeyModifiers.shift;
      if (alt) mods |= KeyModifiers.alt;
      if (meta) mods |= KeyModifiers.win;
      return [ControlCommand.key(vk, mods)];
    }

    if (vkControl != null) {
      return [ControlCommand.key(vkControl, shift ? KeyModifiers.shift : 0)];
    }

    if (_isPrintable(char)) {
      return [for (final r in char!.runes) ControlCommand.char(r)];
    }
    return const [];
  }
}
