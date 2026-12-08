import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Cihaz kimliği ve oturum parolası yardımcıları.
class SkyDeskAuth {
  static const String _deviceIdKey = 'device_id';

  // Karıştırılması kolay karakterler (0/O, 1/I/l) çıkarıldı.
  static const String _passwordAlphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  static const int passwordLength = 8;

  static final Random _random = Random.secure();

  /// Kalıcı, rastgele 9 haneli cihaz kimliği. İlk çalıştırmada üretilir.
  static Future<String> loadOrCreateDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString(_deviceIdKey);
    if (existing != null && RegExp(r'^\d{9}$').hasMatch(existing)) {
      return existing;
    }
    final id = (100000000 + _random.nextInt(900000000)).toString();
    await prefs.setString(_deviceIdKey, id);
    return id;
  }

  /// Her paylaşım oturumu için yeni, rastgele parola.
  static String generatePassword() {
    return List.generate(
      passwordLength,
      (_) => _passwordAlphabet[_random.nextInt(_passwordAlphabet.length)],
    ).join();
  }

  static String normalizePassword(String password) =>
      password.trim().toUpperCase().replaceAll(' ', '');

  /// Relay'e gönderilen token. Parolanın kendisi ağa hiç çıkmaz.
  static String relayToken(String id, String password) {
    final input = 'skydesk:$id:${normalizePassword(password)}';
    return sha256.convert(utf8.encode(input)).toString();
  }
}
