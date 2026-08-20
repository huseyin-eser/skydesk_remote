import 'package:encrypt/encrypt.dart' as encrypt;

class SecureClipboard {
  // ✅ DÜZELTİLDİ: Rastgele üretim yerine iki cihazda da uyuşacak benzersiz sabit anahtarlar tanımlandı.
  // Not: 32 karakter tam olarak 32 byte (256-bit AES), 16 karakter ise 16 byte IV blok boyutuna denk gelir.
  static final _key = encrypt.Key.fromUtf8('SkyDeskRemoteDesktopSecureKey32!'); 
  static final _iv = encrypt.IV.fromUtf8('SkyDeskIVBlock16'); 
  
  // CBC modu uzaktan kontrol mimarilerinde akış güvenliği için en kararlı tercihidir
  static final _encrypter = encrypt.Encrypter(encrypt.AES(_key, mode: encrypt.AESMode.cbc));
  
  /// Düz metni AES-256-CBC standardında şifreler ve Base64 formatında döner
  static String encryptText(String plainText) {
    if (plainText.isEmpty) return "";
    try {
      final encrypted = _encrypter.encrypt(plainText, iv: _iv);
      return encrypted.base64;
    } catch (e) {
      return "";
    }
  }
  
  /// Gelen Base64 formatındaki şifreli metni çözer ve yalın metin haline getirir
  static String decryptText(String encryptedText) {
    if (encryptedText.isEmpty) return "";
    try {
      return _encrypter.decrypt64(encryptedText, iv: _iv);
    } catch (e) {
      return ""; // Çözme hatası durumunda çökmemesi için emniyet bariyeri
    }
  }
}