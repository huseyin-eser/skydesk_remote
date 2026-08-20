class AppConstants {
  static const int maxBufferSizeMB = 35;
  static const int maxBufferSize = maxBufferSizeMB * 1024 * 1024;
  static const int overflowBufferSize = 50 * 1024 * 1024; // 50 MB koruması
  
  // ACK tabanlı akışta bu değer ilk kare tetiklendikten sonra yedek güvenlik sınırı olacaktır
  static const Duration captureInterval = Duration(milliseconds: 250); 
  static const Duration audioInterval = Duration(milliseconds: 15);
  static const int maxHistoryItems = 10;
  static const int maxReconnectAttempts = 3;
  static const Duration reconnectDelay = Duration(seconds: 2);
  
  // Ağ Sunucu Bilgileri
  static const String serverIp = '185.198.72.38';
  static const int serverPort = 9000;
}