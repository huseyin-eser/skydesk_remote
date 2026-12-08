import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'auth.dart';
import 'constants.dart';
import 'native_bridge.dart';
import 'protocol.dart';
import 'screen_receiver.dart';
import 'screen_viewer.dart';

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
  static const int _maxControlLine = 4096;

  final SkyDeskEngine engine = SkyDeskEngine();
  bool isStreaming = false;
  bool isUserConnected = false;
  bool _isStarting = false;
  bool _isConnecting = false;
  Socket? _socket;
  final TextEditingController _idController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  final FocusNode _passwordFocus = FocusNode();
  int _selectedIndex = 0;
  String _myId = "";
  String _sessionPassword = "";
  String _sessionToken = "";
  List<Map<String, dynamic>> _history = [];
  bool isMicOpen = false;
  String _controlTextBuffer = "";

  @override
  void initState() {
    super.initState();
    _loadDeviceId();
    _loadHistory();
  }

  Future<void> _loadDeviceId() async {
    final id = await SkyDeskAuth.loadOrCreateDeviceId();
    if (!mounted) return;
    setState(() => _myId = id);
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

  bool _isValidId(String id) => RegExp(r'^\d{9}$').hasMatch(id);

  // Sistem sesini açıp kapatan tek fonksiyon — hem yerel buton hem uzak komut bunu kullanır
  void _toggleMic({bool notifyRemote = true}) {
    bool newState = !isMicOpen;

    if (newState) {
      if (!engine.startAudioCapture()) {
        newState = false;
        _showError("Sistem sesi yakalanamadı.");
      }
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
    if (isStreaming || _isStarting) return;

    if (!engine.isReady) {
      _showError("Hata: Native Engine (DLL) yüklü değil!");
      return;
    }
    if (_myId.isEmpty) {
      _showError("Cihaz kimliği henüz hazır değil, lütfen tekrar deneyin.");
      return;
    }

    _isStarting = true;
    try {
      final int? initResult = engine.initializeCapture?.call();
      if (initResult != null && initResult != 0) {
        _showError("Masaüstü yakalama başlatılamadı. Hata Kodu: $initResult\n(Eğer RDP kullanıyorsanız fiziksel ekran gerekir.)");
        return;
      }

      final password = SkyDeskAuth.generatePassword();
      final token = SkyDeskAuth.relayToken(_myId, password);

      final socket = await Socket.connect(AppConstants.serverIp, AppConstants.serverPort,
          timeout: const Duration(seconds: 10));
      if (!mounted) {
        socket.destroy();
        return;
      }
      socket.setOption(SocketOption.tcpNoDelay, true);
      socket.write("REG:$_myId:B:$token\n");

      _socket = socket;
      _controlTextBuffer = "";

      setState(() {
        _sessionPassword = password;
        _sessionToken = token;
        isStreaming = true;
        isUserConnected = false;
      });

      socket.listen(
        (data) => _onControlData(socket, data),
        onDone: () => _onControlClosed(socket),
        onError: (_) => _onControlClosed(socket),
        cancelOnError: true,
      );
    } catch (e) {
      _showError("Sunucuya bağlanılamadı.");
      _stopSharing();
    } finally {
      _isStarting = false;
    }
  }

  void _onControlClosed(Socket socket) {
    if (identical(socket, _socket)) _stopSharing();
  }

  void _onControlData(Socket socket, List<int> data) {
    if (!identical(socket, _socket) || data.isEmpty) return;
    try {
      _controlTextBuffer += utf8.decode(data, allowMalformed: true);
      if (_controlTextBuffer.length > _maxControlLine && !_controlTextBuffer.contains('\n')) {
        _controlTextBuffer = "";
        return;
      }
      int idx;
      while ((idx = _controlTextBuffer.indexOf('\n')) != -1) {
        final line = _controlTextBuffer.substring(0, idx).trim();
        _controlTextBuffer = _controlTextBuffer.substring(idx + 1);
        if (line.isEmpty) continue;

        if (line == "VIEWER_JOINED") {
          if (mounted) setState(() => isUserConnected = true);
        } else if (line == "VIEWER_LEFT") {
          if (mounted) setState(() => isUserConnected = false);
        } else if (line == "STOP_STREAM") {
          _stopSharing();
          return;
        } else if (line.startsWith("ERROR:")) {
          final code = line.substring(6);
          _showError(code == "ID_IN_USE"
              ? "Bu ID şu anda başka bir oturumda kullanılıyor."
              : "Sunucu yayını reddetti ($code).");
          _stopSharing();
          return;
        } else if (line == "MIC_TOGGLE") {
          _toggleMic();
        } else {
          ControlCommand.execute(engine, line);
        }
      }
    } catch (e) {
      debugPrint("Kontrol hattı işleme hatası: $e");
    }
  }

  void _connectToRemote() async {
    if (_isConnecting) return;
    final String targetId = _idController.text.trim();
    final String password = SkyDeskAuth.normalizePassword(_passwordController.text);

    if (targetId.isEmpty) {
      _showError("Lütfen bir ID girin.");
      return;
    }
    if (!_isValidId(targetId)) {
      _showError("Geçersiz ID formatı. 9 haneli rakam olmalıdır.");
      return;
    }
    if (password.isEmpty) {
      _showError("Lütfen karşı tarafın ekranında görünen parolayı girin.");
      _passwordFocus.requestFocus();
      return;
    }

    _isConnecting = true;
    try {
      final token = SkyDeskAuth.relayToken(targetId, password);
      final Socket viewerSocket = await Socket.connect(AppConstants.serverIp, AppConstants.serverPort,
          timeout: const Duration(seconds: 10));
      viewerSocket.setOption(SocketOption.tcpNoDelay, true);
      viewerSocket.write("REG:$targetId:V:$token\n");

      if (!mounted) {
        viewerSocket.destroy();
        return;
      }

      _addToHistory(targetId);
      _passwordController.clear();

      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (context) => ScreenReceiver(
            socket: viewerSocket,
            targetId: targetId,
            token: token,
          ),
        ),
      );
    } catch (e) {
      _showError("Uzak cihaza bağlanılamadı.");
    } finally {
      _isConnecting = false;
    }
  }

  void _stopSharing() {
    if (isMicOpen) {
      engine.triggerStopAudioCapture();
      isMicOpen = false;
    }
    final socket = _socket;
    _socket = null;
    socket?.destroy();
    if (mounted) {
      setState(() {
        isStreaming = false;
        isUserConnected = false;
        _sessionPassword = "";
        _sessionToken = "";
      });
    }
  }

  void _showError(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  @override
  void dispose() {
    if (isMicOpen) engine.triggerStopAudioCapture();
    _socket?.destroy();
    _socket = null;
    _idController.dispose();
    _passwordController.dispose();
    _passwordFocus.dispose();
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
                              // Parola her oturumda değiştiği için kaydedilmez; kullanıcıdan istenir
                              _idController.text = item['id'];
                              _passwordController.clear();
                              setState(() => _selectedIndex = 0);
                              WidgetsBinding.instance.addPostFrameCallback((_) {
                                if (mounted) _passwordFocus.requestFocus();
                              });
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
            currentId: _myId,
            token: _sessionToken,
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
                      Row(
                        children: [
                          Expanded(child: _statusRow("Oturum Parolası", _sessionPassword, Colors.amber)),
                          IconButton(
                            tooltip: "Parolayı kopyala",
                            icon: const Icon(Icons.copy, color: Colors.white54, size: 18),
                            onPressed: () => Clipboard.setData(ClipboardData(text: _sessionPassword)),
                          ),
                        ],
                      ),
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
                      label: isMicOpen ? "Sistem Sesini Kapat" : "Sistem Sesini Aç",
                      icon: isMicOpen ? Icons.volume_up : Icons.volume_off,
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
          _idCard("Senin ID'n", _myId.isEmpty ? "..." : _myId),
          const SizedBox(height: 40),
          TextField(
            controller: _idController,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              hintText: "Bağlanılacak Uzak ID girin",
              prefixIcon: Icon(Icons.search),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _passwordController,
            focusNode: _passwordFocus,
            textCapitalization: TextCapitalization.characters,
            autocorrect: false,
            enableSuggestions: false,
            onSubmitted: (_) => _connectToRemote(),
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              hintText: "Karşı tarafın ekranındaki oturum parolası",
              prefixIcon: Icon(Icons.lock_outline),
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