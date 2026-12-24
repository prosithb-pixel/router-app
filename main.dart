import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:network_info_plus/network_info_plus.dart';
import 'package:share_plus/share_plus.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const String relayBaseUrl = 'https://router-relay-s4f8.onrender.com';

void main() {
  runApp(const MangoRouterApp());
}

class MangoRouterApp extends StatelessWidget {
  const MangoRouterApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Mango Router Remote',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF0A6847),
          secondary: const Color(0xFFF39C12),
        ),
        useMaterial3: true,
      ),
      home: const TunnelHomePage(),
    );
  }
}

class TunnelHomePage extends StatefulWidget {
  const TunnelHomePage({super.key});

  @override
  State<TunnelHomePage> createState() => _TunnelHomePageState();
}

class _TunnelHomePageState extends State<TunnelHomePage> {
  final TextEditingController _ipController =
      TextEditingController(text: '192.168.0.1');
  final NetworkInfo _networkInfo = NetworkInfo();

  WebSocketChannel? _channel;
  StreamSubscription? _wsSub;
  bool _isConnecting = false;
  bool _isConnected = false;
  String? _supportLink;
  String _statusText = 'সংযুক্ত নয়';

  @override
  void initState() {
    super.initState();
    _detectGatewayIp();
  }

  Future<void> _detectGatewayIp() async {
    try {
      final gw = await _networkInfo.getWifiGatewayIP();
      if (gw != null && gw.isNotEmpty && mounted) {
        setState(() => _ipController.text = gw);
      }
    } catch (_) {
      // Fallback keeps default/manual IP
    }
  }

  Future<void> _startTunnel() async {
    final routerIp = _ipController.text.trim();
    if (routerIp.isEmpty) {
      _showSnack('দয়া করে রাউটারের IP দিন');
      return;
    }

    setState(() {
      _isConnecting = true;
      _statusText = 'সেশন তৈরি হচ্ছে...';
    });

    try {
      final resp = await http.post(
        Uri.parse('$relayBaseUrl/api/session'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'routerIp': routerIp}),
      );

      if (resp.statusCode != 200) {
        throw Exception('Server returned ${resp.statusCode}');
      }

      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final wsUrl = data['agentWsUrl'] as String;
      final supportLink = data['supportLink'] as String;

      _channel = WebSocketChannel.connect(Uri.parse(wsUrl));
      _wsSub = _channel!.stream.listen(
        (raw) => _handleWsMessage(raw, routerIp),
        onError: (_) => _stopTunnel(reason: 'টানেল এরর হয়েছে'),
        onDone: () => _stopTunnel(reason: 'সেশন বন্ধ হয়েছে'),
      );

      setState(() {
        _isConnected = true;
        _isConnecting = false;
        _supportLink = supportLink;
        _statusText = 'সাপোর্টের জন্য প্রস্তুত ($routerIp)';
      });
    } catch (e) {
      setState(() {
        _isConnecting = false;
        _isConnected = false;
        _statusText = 'সংযোগ ব্যর্থ হয়েছে';
      });
      _showSnack('সার্ভারে কানেক্ট করা যায়নি: $e');
    }
  }

  Future<void> _handleWsMessage(dynamic raw, String defaultIp) async {
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(raw.toString()) as Map<String, dynamic>;
    } catch (_) {
      return;
    }

    if (msg['type'] != 'http_request') return;

    final reqId = msg['reqId'] as String;
    final targetIp = (msg['targetIp'] as String?) ?? defaultIp;
    final method = (msg['method'] as String?) ?? 'GET';
    final path = (msg['path'] as String?) ?? '/';
    final rawHeaders = (msg['headers'] as Map?) ?? {};
    final bodyBase64 = (msg['bodyBase64'] as String?) ?? '';

    final uri = Uri.parse('http://$targetIp$path');
    final request = http.Request(method, uri);

    rawHeaders.forEach((k, v) {
      final key = k.toString().toLowerCase();
      if (key != 'host' && key != 'content-length') {
        request.headers[k.toString()] = v.toString();
      }
    });

    if (bodyBase64.isNotEmpty) {
      request.bodyBytes = base64Decode(bodyBase64);
    }

    try {
      final streamed =
          await request.send().timeout(const Duration(seconds: 12));
      final response = await http.Response.fromStream(streamed);

      _channel?.sink.add(jsonEncode({
        'type': 'http_response',
        'reqId': reqId,
        'status': response.statusCode,
        'headers': response.headers,
        'bodyBase64': base64Encode(response.bodyBytes),
      }));
    } catch (_) {
      _channel?.sink.add(jsonEncode({
        'type': 'http_response',
        'reqId': reqId,
        'status': 502,
        'headers': {'content-type': 'text/plain; charset=utf-8'},
        'bodyBase64': base64Encode(utf8.encode('Router $targetIp unreachable')),
      }));
    }
  }

  void _stopTunnel({String reason = 'সংযুক্ত নয়'}) {
    _wsSub?.cancel();
    _channel?.sink.close();
    _wsSub = null;
    _channel = null;
    if (!mounted) return;
    setState(() {
      _isConnected = false;
      _isConnecting = false;
      _supportLink = null;
      _statusText = reason;
    });
  }

  void _showSnack(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  void dispose() {
    _stopTunnel();
    _ipController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Mango Router Remote'),
        centerTitle: true,
      ),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    Icon(
                      _isConnected ? Icons.router : Icons.wifi_find,
                      size: 48,
                      color: _isConnected ? Colors.green : Colors.orange,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _statusText,
                      style: Theme.of(context).textTheme.titleMedium,
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _ipController,
              enabled: !_isConnected && !_isConnecting,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: 'Router / ONU IP',
                hintText: 'যেমন: 192.168.0.1, 192.168.100.1',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.refresh),
                  onPressed: _isConnected ? null : _detectGatewayIp,
                ),
              ),
            ),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              onPressed: _isConnecting
                  ? null
                  : (_isConnected ? () => _stopTunnel() : _startTunnel),
              icon: Icon(_isConnected ? Icons.stop : Icons.play_arrow),
              label: Text(
                _isConnecting
                    ? 'কানেক্ট হচ্ছে...'
                    : (_isConnected ? 'Stop Session' : 'Start & Get Link'),
              ),
              style: ElevatedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 14),
                backgroundColor:
                    _isConnected ? Colors.red.shade700 : const Color(0xFF0A6847),
                foregroundColor: Colors.white,
              ),
            ),
            if (_supportLink != null) ...[
              const SizedBox(height: 20),
              SelectableText(
                _supportLink!,
                style: const TextStyle(fontSize: 13),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: _supportLink!));
                        _showSnack('লিংক কপি হয়েছে');
                      },
                      icon: const Icon(Icons.copy),
                      label: const Text('Copy Link'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => Share.share(_supportLink!),
                      icon: const Icon(Icons.share),
                      label: const Text('Share'),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
