import 'dart:io';
import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../models/database.dart';
import '../services/wifi_share_server.dart';
import '../i18n/i18n.dart';

/// Передача выбранных видео по Wi-Fi: пока экран открыт, работает сервер.
class WifiShareScreen extends StatefulWidget {
  const WifiShareScreen({super.key, required this.videos});
  final List<Video> videos;

  @override
  State<WifiShareScreen> createState() => _WifiShareScreenState();
}

class _WifiShareScreenState extends State<WifiShareScreen> {
  WifiShareServer? _server;
  List<String> _urls = [];
  String? _error;

  @override
  void initState() {
    super.initState();
    WakelockPlus.enable();
    _start();
  }

  Future<void> _start() async {
    setState(() { _error = null; _urls = []; });
    await _server?.stop();
    try {
      final files = <SharedFile>[];
      for (final v in widget.videos) {
        final file = File(v.filePath);
        if (!await file.exists()) continue;
        final base = v.filePath.split('/').last;
        final dot = base.lastIndexOf('.');
        final ext = dot < 0 ? '' : base.substring(dot);
        var title = v.title.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), ' ').trim();
        if (title.length > 80) title = String.fromCharCodes(title.runes.take(80));
        files.add(SharedFile(v.filePath, '${title.isEmpty ? 'video' : title}$ext', await file.length()));
      }
      final hosts = await WifiShareServer.localAddresses();
      if (!mounted) return;
      if (files.isEmpty || hosts.isEmpty) {
        setState(() => _error = files.isEmpty
            ? tr('Файлы не найдены')
            : tr('Нет локальной сети. Подключитесь к Wi-Fi или включите точку доступа.'));
        return;
      }
      final server = WifiShareServer(files);
      final port = await server.start();
      // Экран успели закрыть, пока сервер запускался.
      if (!mounted) {
        await server.stop();
        return;
      }
      setState(() {
        _server = server;
        _urls = [for (final h in hosts) server.url(h, port)];
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  @override
  void dispose() {
    _server?.stop();
    WakelockPlus.disable();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(tr('Передача по Wi-Fi'))),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (_error != null) ...[
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              ElevatedButton(onPressed: _start, child: Text(tr('Повторить'))),
            ] else if (_urls.isEmpty)
              const CircularProgressIndicator()
            else ...[
              QrImageView(data: _urls.first, size: 240, backgroundColor: Colors.white),
              const SizedBox(height: 16),
              for (final u in _urls) SelectableText(u, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              Text(
                tr('Второе устройство должно быть в той же сети. Не закрывайте этот экран, пока идёт загрузка.'),
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white54),
              ),
            ],
          ]),
        ),
      ),
    );
  }
}
