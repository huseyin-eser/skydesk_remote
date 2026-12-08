import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skydesk_remote/auth.dart';
import 'package:skydesk_remote/protocol.dart';

KeyDownEvent _down(LogicalKeyboardKey logical, PhysicalKeyboardKey physical, {String? character}) {
  return KeyDownEvent(
    logicalKey: logical,
    physicalKey: physical,
    character: character,
    timeStamp: Duration.zero,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SkyDeskAuth', () {
    test('relay token, Node relay ile aynı SHA-256 değerini üretir', () {
      expect(
        SkyDeskAuth.relayToken('123456789', 'ABCD2345'),
        '16232dc6afe575f39e560e487bc889b8d3d7e42fa772a33ec1285bba874dbca4',
      );
    });

    test('parola büyük/küçük harf ve boşluklardan bağımsızdır', () {
      expect(SkyDeskAuth.relayToken('123456789', ' abcd 2345 '), SkyDeskAuth.relayToken('123456789', 'ABCD2345'));
    });

    test('üretilen parola doğru uzunlukta ve karıştırılabilir karakter içermez', () {
      for (var i = 0; i < 200; i++) {
        final p = SkyDeskAuth.generatePassword();
        expect(p.length, SkyDeskAuth.passwordLength);
        expect(RegExp(r'^[A-HJ-NP-Z2-9]+$').hasMatch(p), isTrue, reason: p);
      }
    });
  });

  group('Packet', () {
    test('görüntü başlığı', () {
      final h = ByteData.sublistView(Packet.videoHeader(1000, 1440, 810, 1234567890123));
      expect(h.lengthInBytes, Packet.headerSize);
      expect(h.getUint8(0), Packet.typeVideo);
      expect(h.getUint32(1, Endian.big), 1000);
      expect(h.getUint16(5, Endian.big), 1440);
      expect(h.getUint16(7, Endian.big), 810);
      expect(h.getInt64(9, Endian.big), 1234567890123);
    });

    test('ses başlığı 96 kHz örnekleme hızını taşıyabilir', () {
      final h = ByteData.sublistView(Packet.audioHeader(3840, 96000, 2));
      expect(h.getUint8(0), Packet.typeAudio);
      expect(h.getUint32(1, Endian.big), 3840);
      expect(h.getUint32(5, Endian.big), 96000);
      expect(h.getUint8(9), 2);
    });
  });

  group('KeyboardMapper', () {
    test('noktalama işaretleri sanal tuş değil karakter olarak gönderilir', () {
      // Eskiden "_" VK_SLEEP (95), "." VK_DELETE (46), "[" VK_LWIN (91) olarak basılıyordu
      for (final ch in ['_', '.', '-', '!', '[', '%', '(']) {
        final cmds = KeyboardMapper.toCommands(
          _down(LogicalKeyboardKey(ch.codeUnitAt(0)), PhysicalKeyboardKey.minus, character: ch),
        );
        expect(cmds, ['CHAR:${ch.codeUnitAt(0)}'], reason: ch);
      }
    });

    test('Türkçe ve BMP dışı karakterler tam kod noktası olarak gönderilir', () {
      expect(
        KeyboardMapper.toCommands(_down(LogicalKeyboardKey(0x15F), PhysicalKeyboardKey.semicolon, character: 'ş')),
        ['CHAR:${'ş'.runes.first}'],
      );
      expect(
        KeyboardMapper.toCommands(_down(LogicalKeyboardKey(0x1F600), PhysicalKeyboardKey.keyA, character: '😀')),
        ['CHAR:128512'],
      );
    });

    test('kontrol tuşları sanal tuş kodu ile gönderilir', () {
      expect(KeyboardMapper.toCommands(_down(LogicalKeyboardKey.enter, PhysicalKeyboardKey.enter)), ['KEY:13:0']);
      expect(KeyboardMapper.toCommands(_down(LogicalKeyboardKey.arrowLeft, PhysicalKeyboardKey.arrowLeft)), ['KEY:37:0']);
      expect(KeyboardMapper.toCommands(_down(LogicalKeyboardKey.f5, PhysicalKeyboardKey.f5)), ['KEY:116:0']);
    });

    test('tuş tekrarı da iletilir, tuş bırakma iletilmez', () {
      final repeat = KeyRepeatEvent(
        logicalKey: LogicalKeyboardKey.backspace,
        physicalKey: PhysicalKeyboardKey.backspace,
        timeStamp: Duration.zero,
      );
      expect(KeyboardMapper.toCommands(repeat), ['KEY:8:0']);
      final up = KeyUpEvent(
        logicalKey: LogicalKeyboardKey.backspace,
        physicalKey: PhysicalKeyboardKey.backspace,
        timeStamp: Duration.zero,
      );
      expect(KeyboardMapper.toCommands(up), isEmpty);
    });

    testWidgets('Ctrl+C kısayolu değiştirici ile gönderilir', (tester) async {
      final sent = <String>[];
      final focus = FocusNode();
      await tester.pumpWidget(Focus(
        focusNode: focus,
        autofocus: true,
        onKeyEvent: (node, event) {
          sent.addAll(KeyboardMapper.toCommands(event));
          return KeyEventResult.handled;
        },
        child: const SizedBox(),
      ));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(sent, ['KEY:67:1']);
      focus.dispose();
    });
  });
}
