import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';
import 'dart:io';
import 'native_bridge.dart';
import 'screen_viewer.dart';
import 'screen_receiver.dart';
import 'constants.dart';
import 'dart:async';
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await windowManager.ensureInitialized();
  WindowOptions windowOptions = const WindowOptions(size: Size(1200, 800), center: true, title: "SKYDESK");
  windowManager.waitUntilReadyToShow(windowOptions, () async {
    await windowManager.show();
    await windowManager.focus();
  });
  runApp(const SkyDeskApp());
}

class SkyDeskApp extends StatelessWidget {
  const SkyDeskApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: true, colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF0066FF))),
      home: const DashboardScreen(),
    );
  }
}

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});
  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  final SkyDeskEngine engine = SkyDeskEngine();
  bool isStreaming = false;
  bool isUserConnected = false;
  bool _isProcessingConnection = false;
  Socket? _socket;
  final TextEditingController _idController = TextEditingController();
  int _selectedIndex = 0;
  String _myId = "";
  List<Map<String, dynamic>> _history = [];
  bool isMicOpen = false;
  String _controlTextBuffer = "";

  final StreamController<void> _ackStreamController = StreamController<void>.broadcast();

  @override
  void initState() {
    super.initState();
    _myId = "${(Platform.localHostname.hashCode.abs() % 900000000) + 100000000}";
    _loadHistory();
  }

  Future<void> _loadHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final String? historyData = prefs.getString('connection_history');

      if (historyData != null) {
        if (!mounted) return;
        setState(() {
          Iterable decoded = json.decode(historyData);
          _history = decoded.map((item) => Map<String, dynamic>.from(item)).toList();
        });
      }
    } catch (e) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('connection_history');
      debugPrint("Hatalı veri temizlendi: $e");
    }
  }

  void _addToHistory(String id) async {
    if (id.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();

    if (!mounted) return;
    setState(() {
      _history.removeWhere((element) => element['id'] == id);
      _history.insert(0, {
        'id': id,
        'lastUsed': DateTime.now().toIso8601String(),
      });
      if (_history.length > AppConstants.maxHistoryItems) _history.removeLast();
    });

    String jsonString = json.encode(_history);
    await prefs.setString('connection_history', jsonString);
  }

  void _clearHistory() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('connection_history');
    if (!mounted) return;
    setState(() {
      _history.clear();
    });
  }

  bool _isValidId(String id) {
    final regex = RegExp(r'^\d{9}$');
    return regex.hasMatch(id);
  }

  // ✅ Mikrofonu değiştiren tek fonksiyon — hem yerel buton hem uzak komut bunu kullanır
  void _toggleMic({bool notifyRemote = true}) {
    final bool newState = !isMicOpen;

    if (newState) {
      engine.initializeAudioCapture?.call();
    } else {
      engine.triggerStopAudioCapture();
    }

    if (mounted) {
      setState(() => isMicOpen = newState);
    } else {
      isMicOpen = newState;
    }

    // Karşı tarafa (receiver'a) güncel durumu bildir
    if (notifyRemote && _socket != null) {
      try {
        _socket!.write("MIC_STATE:${newState ? 1 : 0}\n");
      } catch (_) {}
    }
  }

  void _startSharing() async {
    if (isStreaming) return;

    if (!engine.isReady) {
      _showError("Hata: Native Engine (DLL) yüklü değil!");
      return;
    }

    try {
      int? initResult = engine.initializeCapture?.call();
      debugPrint("🔌 [SKYDESK ENGINE] InitializeCapture sonucu: $initResult");

      if (initResult != null && initResult != 0) {
        _showError("Masaüstü yakalama başlatılamadı. Hata Kodu: $initResult\n(Eğer RDP kullanıyorsanız fiziksel ekran gerekir.)");
        return;
      }

      engine.setQualityScale?.call(0.85);

      _socket = await Socket.connect(AppConstants.serverIp, AppConstants.serverPort);
      _socket!.setOption(SocketOption.tcpNoDelay, true);

      _socket!.write("REG:$_myId:B\n");
      await _socket!.flush();

      setState(() {
        isStreaming = true;
        isUserConnected = false;
      });

      _socket!.listen((data) {
        if (data.isEmpty) return;
        try {
          _controlTextBuffer += utf8.decode(data, allowMalformed: true);
          int idx;
          while ((idx = _controlTextBuffer.indexOf('\n')) != -1) {
            final line = _controlTextBuffer.substring(0, idx).trim();
            _controlTextBuffer = _controlTextBuffer.substring(idx + 1);

            if (line.isEmpty) continue;

            if (line == "ACK") {
              _ackStreamController.add(null);
              continue;
            }

            if (line == "VIEWER_JOINED" && !_isProcessingConnection) {
              _isProcessingConnection = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) {
                  setState(() => isUserConnected = true);
                  _isProcessingConnection = false;
                }
              });
              continue;
            }
            else if (line == "VIEWER_LEFT") {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) setState(() => isUserConnected = false);
              });
              continue;
            }
            else if (line == "BROADCASTER_LEFT" || line == "STOP_STREAM") {
              _stopSharing();
              break;
            }
            // ✅ Receiver'dan gelen mikrofon açma/kapama talebi
            else if (line == "MIC_TOGGLE") {
              _toggleMic();
              continue;
            }

            int firstColon = line.indexOf(':');
            if (firstColon == -1) continue;

            String command = line.substring(0, firstColon);
            String params = line.substring(firstColon + 1);
            final parts = params.split(':');

            switch (command) {
              case "M_MOVE":
                if (parts.length >= 2) {
                  double? x = double.tryParse(parts[0]);
                  double? y = double.tryParse(parts[1]);
                  if (x != null && y != null) engine.moveMouse?.call(x, y);
                }
                break;
              case "M_DOWN":
                engine.leftMouseDown?.call();
                break;
              case "M_UP":
                engine.leftMouseUp?.call();
                break;
              case "M_RIGHT":
                engine.rightClick?.call();
                break;
              case "KEY":
                if (parts.isNotEmpty) {
                  int? code = int.tryParse(parts[0]);
                  if (code != null) engine.sendKeyPress?.call(code);
                }
                break;
              case "WHEEL":
                if (parts.isNotEmpty) {
                  int? delta = int.tryParse(parts[0]);
                  if (delta != null) engine.mouseScroll?.call(delta);
                }
                break;
            }
          }
        } catch (e) {
          debugPrint("Kontrol hattı işleme hatası: $e");
        }
      },
      onDone: () => _stopSharing(),
      onError: (e) => _stopSharing());

    } catch (e) {
      _stopSharing();
    }
  }

  void _connectToRemote() async {
    String targetId = _idController.text.trim();

    if (targetId.isEmpty) {
      _showError("Lütfen bir ID girin.");
      return;
    }

    if (!_isValidId(targetId)) {
      _showError("Geçersiz ID formatı. 9 haneli rakam olmalıdır.");
      return;
    }

    try {
      Socket viewerSocket = await Socket.connect(AppConstants.serverIp, AppConstants.serverPort);
      viewerSocket.setOption(SocketOption.tcpNoDelay, true);

      viewerSocket.write("REG:$targetId:V\n");
      await viewerSocket.flush();

      _addToHistory(targetId);

      if (!mounted) {
        viewerSocket.destroy();
        return;
      }

      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (context) => ScreenReceiver(
            socket: viewerSocket,
            targetId: targetId,
          ),
        ),
      );
    } catch (e) {
      _showError("Uzak cihaza bağlanılamadı.");
    }
  }

  void _stopSharing() {
    if (isMicOpen) {
      engine.triggerStopAudioCapture();
      isMicOpen = false;
    }
    if (_socket != null) {
      _socket!.destroy();
      _socket = null;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => isStreaming = false);
    });
  }

  void _showError(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  @override
  void dispose() {
    _ackStreamController.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5F7FA),
      body: Row(
        children: [
          NavigationRail(
            backgroundColor: const Color(0xFF1A1A2E),
            selectedIndex: _selectedIndex,
            onDestinationSelected: (i) => setState(() => _selectedIndex = i),
            labelType: NavigationRailLabelType.all,
            destinations: const [
              NavigationRailDestination(icon: Icon(Icons.connected_tv, color: Colors.blue), label: Text('Bağlan', style: TextStyle(color: Colors.white))),
              NavigationRailDestination(icon: Icon(Icons.history, color: Colors.grey), label: Text('Geçmiş', style: TextStyle(color: Colors.white))),
              NavigationRailDestination(icon: Icon(Icons.settings, color: Colors.grey), label: Text('Ayarlar', style: TextStyle(color: Colors.white))),
            ],
          ),
          Expanded(
            child: isStreaming
                ? _buildStreamingView()
                : _buildNavigationContent(),
          ),
        ],
      ),
    );
  }

  Widget _buildNavigationContent() {
    switch (_selectedIndex) {
      case 0:
        return _buildMainContent();
      case 1:
        return _buildHistoryContent();
      case 2:
        return _buildSettingsContent();
      default:
        return _buildMainContent();
    }
  }

  Widget _buildSettingsContent() {
    return Padding(
      padding: const EdgeInsets.all(40),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text("AYARLAR", style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
          const SizedBox(height: 20),
          ListTile(
            leading: const Icon(Icons.delete_sweep, color: Colors.red),
            title: const Text("Bağlantı Geçmişini Temizle"),
            subtitle: const Text("Tüm kaydedilmiş geçmiş cihaz ID verilerini siler."),
            onTap: _clearHistory,
          )
        ],
      ),
    );
  }

  Widget _buildHistoryContent() {
    return Padding(
      padding: const EdgeInsets.all(40),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text("GEÇMİŞ BAĞLANTILAR", style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
          const SizedBox(height: 20),
          _history.isEmpty
              ? const Text("Henüz bir bağlantı geçmişi yok.")
              : Expanded(
                  child: ListView.builder(
                    itemCount: _history.length,
                    itemBuilder: (context, index) {
                      final item = _history[index];
                      return Card(
                        child: ListTile(
                          leading: const Icon(Icons.history),
                          title: Text("Cihaz ID: ${item['id']}"),
                          subtitle: Text("Tarih: ${item['lastUsed'].split('T')[0]}"),
                          trailing: IconButton(
                            icon: const Icon(Icons.play_arrow, color: Colors.green),
                            onPressed: () {
                              _idController.text = item['id'];
                              _connectToRemote();
                            },
                          ),
                        ),
                      );
                    },
                  ),
                ),
        ],
      ),
    );
  }

  Widget _buildStreamingView() {
    return Container(
      color: const Color(0xFF0F0F1E),
      child: Stack(
        children: [
          ScreenViewer(
            engine: engine,
            ackStream: _ackStreamController.stream,
            currentId: _myId,
            isMicOpen: isMicOpen,
          ),
          Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  isMicOpen ? Icons.sensors : Icons.sensors_off,
                  size: 80,
                  color: isMicOpen ? Colors.blue : Colors.grey,
                ),
                const SizedBox(height: 20),
                const Text(
                  "EKRAN PAYLAŞIMI AKTİF",
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 1.5,
                  ),
                ),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(15),
                  margin: const EdgeInsets.symmetric(horizontal: 50),
                  decoration: BoxDecoration(
                    color: Colors.white10,
                    borderRadius: BorderRadius.circular(15),
                    border: Border.all(color: Colors.blue.withValues(alpha: 0.3)),
                  ),
                  child: Column(
                    children: [
                      _statusRow("Senin ID'n", _myId, Colors.blue),
                      const Divider(color: Colors.white10),
                      _statusRow(
                        "Uzak İzleyici",
                        isUserConnected ? "Kullanıcı Bağlandı" : "Bağlantı Bekleniyor...",
                        isUserConnected ? Colors.green : Colors.orange,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 50),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    _controlButton(
                      label: isMicOpen ? "Sesi Kapat" : "Sesi Aç",
                      icon: isMicOpen ? Icons.mic : Icons.mic_off,
                      color: isMicOpen ? Colors.blue : Colors.redAccent,
                      onPressed: () => _toggleMic(),
                    ),
                    const SizedBox(width: 30),
                    _controlButton(
                      label: "Durdur",
                      icon: Icons.stop_circle,
                      color: Colors.red,
                      onPressed: _stopSharing,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _controlButton({
    required String label,
    required IconData icon,
    required Color color,
    required VoidCallback onPressed,
  }) {
    return Column(
      children: [
        ElevatedButton(
          onPressed: onPressed,
          style: ElevatedButton.styleFrom(
            backgroundColor: color,
            foregroundColor: Colors.white,
            shape: const CircleBorder(),
            padding: const EdgeInsets.all(20),
            elevation: 10,
          ),
          child: Icon(icon, size: 30),
        ),
        const SizedBox(height: 10),
        Text(
          label,
          style: const TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w500),
        ),
      ],
    );
  }

  Widget _statusRow(String label, String value, Color color) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(color: Colors.grey)),
          Text(value, style: TextStyle(color: color, fontWeight: FontWeight.bold)),
        ],
      ),
    );
  }

  Widget _buildMainContent() {
    return Padding(
      padding: const EdgeInsets.all(40),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text("SKYDESK", style: TextStyle(fontSize: 32, fontWeight: FontWeight.bold)),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: isStreaming ? Colors.green.withValues(alpha: 0.2) : Colors.red.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: isStreaming ? Colors.green : Colors.red),
                ),
                child: Text(
                  isStreaming ? "● YAYIN AÇIK" : "○ YAYIN KAPALI",
                  style: TextStyle(color: isStreaming ? Colors.green : Colors.red, fontWeight: FontWeight.bold),
                ),
              )
            ],
          ),
          const SizedBox(height: 30),
          _idCard("Senin ID'n", _myId),
          const SizedBox(height: 40),
          TextField(
            controller: _idController,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              hintText: "Bağlanılacak Uzak ID girin",
              prefixIcon: Icon(Icons.search),
            ),
          ),
          const SizedBox(height: 20),
          Row(
            children: [
              ElevatedButton.icon(
                onPressed: _startSharing,
                icon: const Icon(Icons.share),
                label: const Text("Ekranımı Paylaş"),
                style: ElevatedButton.styleFrom(minimumSize: const Size(180, 50)),
              ),
              const SizedBox(width: 15),
              ElevatedButton.icon(
                onPressed: _connectToRemote,
                icon: const Icon(Icons.login),
                label: const Text("Cihaza Bağlan"),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.green,
                  foregroundColor: Colors.white,
                  minimumSize: const Size(180, 50),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _idCard(String t, String v) => Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12), boxShadow: const [BoxShadow(color: Colors.black12, blurRadius: 10)]),
        child: Column(children: [Text(t), Text(v, style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold, color: Colors.blue))]),
      );
}