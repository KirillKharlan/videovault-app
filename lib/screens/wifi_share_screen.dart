import 'dart:io';
import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../models/database.dart';
import '../services/wifi_share_server.dart';
import '../i18n/i18n.dart';

/// Передача выбранных видео по Wi-Fi: пока экран открыт, работает сервер.
class WifiShareScreen extends StatefulWidget {
  const WifiShareScreen({super.key, required this.videos, this.browse = false, this.album});
  final Album? album;
  final List<Video> videos;
  /// Получатель сам выбирает из списка (отправитель ничего не отмечал).
  final bool browse;

  @override
  State<WifiShareScreen> createState() => _WifiShareScreenState();
}

class _WifiShareScreenState extends State<WifiShareScreen> {
  WifiShareServer? _server;
  List<String> _urls = [];
  int _port = 0;
  List<String> _hosts = [];
  bool _forApp = true;
  final _sentFiles = <int>{};
  String _sending = '';
  int _percent = -1;

  void _onProgress(int index, int sent) {
    final file = _server?.files[index];
    if (!mounted || file == null || file.size == 0) return;
    final percent = sent * 100 ~/ file.size;
    if (percent == _percent && file.title == _sending) return;
    setState(() {
      _sending = file.title;
      _percent = percent;
      if (sent >= file.size) _sentFiles.add(index);
    });
  }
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
        final thumb = v.thumbnailPath;
        files.add(SharedFile(
          v.filePath,
          '${title.isEmpty ? 'video' : title}$ext',
          await file.length(),
          title: v.title,
          duration: v.duration,
          thumbPath: thumb != null && await File(thumb).exists() ? thumb : null,
        ));
      }
      final hosts = await WifiShareServer.localAddresses();
      if (!mounted) return;
      if (files.isEmpty || hosts.isEmpty) {
        setState(() => _error = files.isEmpty
            ? tr('Файлы не найдены')
            : tr('Нет локальной сети. Подключитесь к Wi-Fi или включите точку доступа.'));
        return;
      }
      final album = widget.album;
      final server = WifiShareServer(
        files,
        browse: widget.browse,
        album: album == null ? null : {'name': album.name, 'icon': album.icon, 'color': album.color},
        onProgress: _onProgress,
      );
      final port = await server.start();
      // Экран успели закрыть, пока сервер запускался.
      if (!mounted) {
        await server.stop();
        return;
      }
      setState(() {
        _server = server;
        _hosts = hosts;
        _port = port;
        _urls = [for (final h in hosts) server.url(h, port, forApp: _forApp)];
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
              SegmentedButton<bool>(
                segments: [
                  const ButtonSegment(value: true, label: Text('VideoVault')),
                  ButtonSegment(value: false, label: Text(tr('Браузер'))),
                ],
                selected: {_forApp},
                onSelectionChanged: (s) => setState(() {
                  _forApp = s.first;
                  _urls = [for (final h in _hosts) _server!.url(h, _port, forApp: _forApp)];
                }),
              ),
              const SizedBox(height: 16),
              QrImageView(data: _urls.first, size: 240, backgroundColor: Colors.white),
              const SizedBox(height: 16),
              for (final u in _urls) SelectableText(u, textAlign: TextAlign.center),
              if (_percent >= 0) ...[
                const SizedBox(height: 16),
                Text('$_sending — $_percent%', maxLines: 2, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 8),
                LinearProgressIndicator(value: _percent / 100),
                const SizedBox(height: 8),
                Text(trf('Отправлено видео: {0}', ['${_sentFiles.length}'])),
              ],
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
