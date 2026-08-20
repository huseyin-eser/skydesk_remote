import 'package:flutter/material.dart';
import 'native_bridge.dart';

class BroadcasterScreen extends StatefulWidget {
  const BroadcasterScreen({super.key});

  @override
  State<BroadcasterScreen> createState() => _BroadcasterScreenState();
}

// 📍 DÜZELTİLDİ: Sınıf ismi _BroadcasterScreenState olarak düzeltildi
class _BroadcasterScreenState extends State<BroadcasterScreen> {
  final SkyDeskEngine _engine = SkyDeskEngine();
  bool isUserConnected = false;
  bool _isProcessingConnection = false; 

  void updateConnectionStatus(bool status) {
    if (!mounted || isUserConnected == status || _isProcessingConnection) return;

    _isProcessingConnection = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        setState(() {
          isUserConnected = status;
          _isProcessingConnection = false;
        });
      }
    });
  }

  void _handleStopStreaming() {
    // TODO: Burada ana soket nesneni kapatmalısın (örn: socket?.destroy())
    if (mounted) {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF1A1A2E),
      body: SafeArea( 
        child: Stack(
          children: [
            // Ana İçerik
            Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.cast_connected, size: 100, color: Colors.blue),
                  const SizedBox(height: 20),
                  const Text(
                    "Ekran Paylaşımı Aktif",
                    style: TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.bold),
                  ),
                  const Padding(
                    padding: EdgeInsets.all(16.0),
                    child: Text(
                      "Şu anda masaüstünüz uzak kullanıcıya aktarılıyor.",
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.grey, fontSize: 16),
                    ),
                  ),
                  const SizedBox(height: 30),
                  ElevatedButton.icon(
                    onPressed: _handleStopStreaming,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.redAccent,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                    ),
                    icon: const Icon(Icons.stop),
                    label: const Text("Yayınlamayı Durdur"),
                  ),
                ],
              ),
            ),
            
            // SAĞ ÜST: Kullanıcı Bağlantı Göstergesi
            Positioned(
              top: 20, 
              right: 20,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 300),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  // 📍 DÜZELTİLDİ: Deprecated olan withOpacity yerine güncel .withValues kullanıldı
                  color: Colors.black.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: isUserConnected ? Colors.green : Colors.redAccent,
                    width: 1.5,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.circle, 
                      color: isUserConnected ? Colors.green : Colors.redAccent, 
                      size: 12
                    ),
                    const SizedBox(width: 8),
                    Text(
                      isUserConnected ? "Uzak Kullanıcı Bağlı" : "Bağlantı Bekleniyor...",
                      style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w500),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}