import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

const Color kBgColor = Color(0xFF0F172A);
const String _channelName = 'voice_tag/native';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
    statusBarBrightness: Brightness.dark,
    systemNavigationBarColor: kBgColor,
    systemNavigationBarIconBrightness: Brightness.light,
  ));
  runApp(const VoiceTagApp());
}

class VoiceTagApp extends StatelessWidget {
  const VoiceTagApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Capturn',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        scaffoldBackgroundColor: kBgColor,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF38BDF8),
          brightness: Brightness.dark,
        ),
      ),
      home: const WebShellPage(),
    );
  }
}

/// 앱에 번들된 assets/web 을 127.0.0.1 HTTP 로 서빙한다.
/// (http://127.0.0.1 은 secure context 라서 getUserMedia / 클립보드 / WebSocket 이 모두 동작)
class _LocalAssetServer {
  HttpServer? _server;
  int port = 0;
  final Map<String, Uint8List> _cache = {};

  Future<void> start() async {
    Object? lastError;
    for (final candidate in [8731, 8732, 8733, 8734, 8735, 0]) {
      try {
        final server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          candidate,
          shared: false,
        );
        _server = server;
        port = server.port;
        server.listen(_handle);
        return;
      } catch (e) {
        lastError = e;
      }
    }
    throw StateError('로컬 서버를 시작하지 못했습니다: $lastError');
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      var rel = Uri.decodeComponent(req.uri.path);
      if (rel.isEmpty || rel == '/') rel = '/index.html';
      rel = rel.replaceAll('\\', '/');
      if (rel.contains('..')) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      final key = 'assets/web$rel';
      Uint8List? bytes = _cache[key];
      if (bytes == null) {
        try {
          final data = await rootBundle.load(key);
          bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
          _cache[key] = bytes;
        } catch (_) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
      }
      req.response.headers
        ..set(HttpHeaders.contentTypeHeader, _mime(rel))
        ..set(HttpHeaders.cacheControlHeader, 'no-store')
        ..set(HttpHeaders.contentLengthHeader, bytes.length.toString());
      req.response.add(bytes);
      await req.response.close();
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  static String _mime(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.html')) return 'text/html; charset=utf-8';
    if (lower.endsWith('.js')) return 'application/javascript; charset=utf-8';
    if (lower.endsWith('.json')) return 'application/manifest+json; charset=utf-8';
    if (lower.endsWith('.css')) return 'text/css; charset=utf-8';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.svg')) return 'image/svg+xml';
    if (lower.endsWith('.ico')) return 'image/x-icon';
    return 'application/octet-stream';
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }
}

class WebShellPage extends StatefulWidget {
  const WebShellPage({super.key});

  @override
  State<WebShellPage> createState() => _WebShellPageState();
}

class _WebShellPageState extends State<WebShellPage> {
  final _server = _LocalAssetServer();
  final MethodChannel _native = const MethodChannel(_channelName);
  WebViewController? _controller;
  String? _error;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      await _server.start();
      final port = _server.port;
      final controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(kBgColor)
        ..addJavaScriptChannel('VoiceTag', onMessageReceived: _onBridgeMessage)
        ..setNavigationDelegate(NavigationDelegate(
          onPageFinished: (_) {
            if (mounted) setState(() => _ready = true);
          },
          onWebResourceError: (err) {
            // 메인 문서 로드 실패만 화면에 표시 (CDN 실패 등은 앱 내부에서 처리)
            if (err.isForMainFrame ?? false) {
              if (mounted) setState(() => _error = '페이지를 불러오지 못했습니다: ${err.description}');
            }
          },
          onNavigationRequest: (req) {
            final url = req.url;
            if (url.startsWith('http://127.0.0.1:$port/') ||
                url == 'http://127.0.0.1:$port' ||
                url.startsWith('http://localhost:$port/') ||
                url == 'http://localhost:$port' ||
                url.startsWith('about:') ||
                url.startsWith('blob:') ||
                url.startsWith('data:')) {
              return NavigationDecision.navigate;
            }
            return NavigationDecision.prevent;
          },
        ));

      if (controller.platform is AndroidWebViewController) {
        final android = controller.platform as AndroidWebViewController;
        await android.setMediaPlaybackRequiresUserGesture(false);
        await android.setOnPlatformPermissionRequest(_handleWebPermission);
        await android.setOnShowFileSelector(_handleFileSelector);
      }

      // 저장/복사 브리지 초기화 값 (콘텐츠 로드 전에 주입)
      if (mounted) {
        setState(() => _controller = controller);
      }
      await controller.loadRequest(Uri.parse('http://127.0.0.1:$port/'));
    } catch (e) {
      if (mounted) setState(() => _error = '앱을 시작하지 못했습니다: $e');
    }
  }

  /// 웹의 getUserMedia 요청 → 안드로이드 런타임 권한 요청 후 WebView 에 허용 전달
  Future<void> _handleWebPermission(PlatformWebViewPermissionRequest request) async {
    try {
      if (request.types.contains(WebViewPermissionResourceType.microphone)) {
        var status = await Permission.microphone.status;
        if (!status.isGranted) {
          status = await Permission.microphone.request();
        }
        if (status.isGranted) {
          await request.grant();
          return;
        }
      }
      await request.deny();
    } catch (_) {
      try {
        await request.deny();
      } catch (_) {}
    }
  }

  /// <input type="file"> 클릭 → 네이티브 문서 선택기로 오디오 파일 선택
  Future<List<String>> _handleFileSelector(FileSelectorParams params) async {
    try {
      final uri = await _native.invokeMethod<String>('pickAudio');
      if (uri != null && uri.isNotEmpty) return <String>[uri];
    } catch (_) {}
    return <String>[];
  }

  Future<void> _onBridgeMessage(JavaScriptMessage message) async {
    try {
      final data = jsonDecode(message.message) as Map<String, dynamic>;
      final action = data['action'];
      if (action == 'saveText') {
        final name = (data['name'] as String?) ?? '회의자막.txt';
        final text = (data['text'] as String?) ?? '';
        final location = await _native.invokeMethod<String>(
          'saveText',
          <String, dynamic>{'name': name, 'text': text},
        );
        await _notify('텍스트 파일로 저장했습니다.\n$location');
      } else if (action == 'copyText') {
        final text = (data['text'] as String?) ?? '';
        await Clipboard.setData(ClipboardData(text: text));
        await _notify('대화록을 복사했습니다.');
      }
    } catch (e) {
      await _notify('처리에 실패했습니다: $e');
    }
  }

  Future<void> _notify(String msg) async {
    final controller = _controller;
    if (controller == null) return;
    try {
      await controller.runJavaScript('window.__vtNotify && window.__vtNotify(${jsonEncode(msg)});');
    } catch (_) {}
  }

  @override
  void dispose() {
    _server.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return PopScope(
      // WebView 히스토리가 있으면 뒤로 가기, 아니면 앱 종료
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (controller != null) {
          try {
            if (await controller.canGoBack()) {
              await controller.goBack();
              return;
            }
          } catch (_) {}
        }
        if (mounted) {
          SystemNavigator.pop();
        }
      },
      child: Scaffold(
        backgroundColor: kBgColor,
        body: SafeArea(
          child: _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white70),
                    ),
                  ),
                )
              : Stack(
                  children: [
                    if (controller != null)
                      WebViewWidget(controller: controller),
                    if (!_ready)
                      const Center(
                        child: CircularProgressIndicator(color: Color(0xFF38BDF8)),
                      ),
                  ],
                ),
        ),
      ),
    );
  }
}
