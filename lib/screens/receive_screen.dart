import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_video_thumbnail_plus/flutter_video_thumbnail_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../models/database.dart';
import '../i18n/i18n.dart';

const _extensions = {'mp4', 'mkv', 'webm', 'mov', '3gp', 'm4a', 'mp3', 'opus', 'ogg', 'aac', 'flac', 'wav'};

/// Адрес отправителя из videovault://receive?u=…; только локальная сеть.
Uri? parseReceiveLink(String? link) {
  final u = Uri.tryParse(Uri.tryParse(link ?? '')?.queryParameters['u'] ?? '');
  if (u == null || u.scheme != 'http' || !u.path.endsWith('/')) return null;
  final host = InternetAddress.tryParse(u.host);
  if (host == null || host.type != InternetAddressType.IPv4) return null;
  final b = host.rawAddress;
  final local = b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] <= 31) || (b[0] == 192 && b[1] == 168);
  return local ? u : null;
}

class _Item {
  _Item(this.index, Map<String, dynamic> m)
      : name = '${m['name']}',
        title = '${m['title']}',
        size = (m['size'] as num).toInt(),
        duration = (m['duration'] as num?)?.toInt() ?? 0,
        hasThumb = m['thumb'] == true;
  final int index;
  final String name, title;
  final int size, duration;
  final bool hasThumb;
}

/// Приём видео с другого телефона прямо в библиотеку.
class ReceiveScreen extends StatefulWidget {
  const ReceiveScreen({super.key, required this.base});
  final Uri base;

  @override
  State<ReceiveScreen> createState() => _ReceiveScreenState();
}

class _ReceiveScreenState extends State<ReceiveScreen> {
  final _client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  List<_Item>? _items;
  final _selected = <int>{};
  bool _busy = false;
  int _current = 0, _total = 0, _added = 0;
  double _progress = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    WakelockPlus.enable();
    _loadList();
  }

  @override
  void dispose() {
    _client.close(force: true);
    WakelockPlus.disable();
    super.dispose();
  }

  Future<HttpClientResponse> _get(String path) async {
    final request = await _client.getUrl(widget.base.resolve(path));
    request.followRedirects = false;
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) throw HttpException('HTTP ${response.statusCode}');
    return response;
  }

  Future<void> _loadList() async {
    setState(() => _error = null);
    try {
      final json = jsonDecode(await utf8.decodeStream(await _get('list'))) as Map<String, dynamic>;
      final list = json['files'] as List;
      final items = [for (var i = 0; i < list.length; i++) _Item(i, list[i] as Map<String, dynamic>)];
      if (!mounted) return;
      setState(() => _items = items);
      // Отправитель уже выбрал видео — качаем сразу.
      if (json['browse'] != true) {
        _selected.addAll(items.map((e) => e.index));
        await _download();
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _download() async {
    final queue = _items!.where((e) => _selected.contains(e.index)).toList();
    setState(() {
      _busy = true;
      _error = null;
      _total = queue.length;
      _current = 0;
    });
    try {
      for (final item in queue) {
        if (!mounted) return;
        setState(() {
          _current++;
          _progress = 0;
        });
        await _receive(item);
        _selected.remove(item.index); // при повторе уже скачанное не качаем
        _added++;
      }
    } catch (e) {
      if (mounted) _error = '$e';
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _receive(_Item item) async {
    final root = (await getApplicationDocumentsDirectory()).path;
    final videos = await Directory('$root/videos').create(recursive: true);
    final dot = item.name.lastIndexOf('.');
    final ext = dot < 0 ? '' : item.name.substring(dot + 1).toLowerCase();
    if (!_extensions.contains(ext)) throw FormatException(item.name);
    var safe = item.title.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_').trim();
    if (safe.length > 60) safe = String.fromCharCodes(safe.runes.take(60));
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final path = '${videos.path}/${safe.isEmpty ? 'video' : safe}_$stamp.$ext';

    final part = File('$path.part');
    final sink = part.openWrite();
    var done = 0, shown = 0;
    try {
      final response = await _get('${item.index}');
      await sink.addStream(response.map((chunk) {
        done += chunk.length;
        final percent = item.size > 0 ? done * 100 ~/ item.size : 0;
        if (percent != shown && mounted) {
          shown = percent;
          setState(() => _progress = percent / 100);
        }
        return chunk;
      }));
      await sink.close();
      if (done != item.size) throw const HttpException('incomplete');
      await part.rename(path);
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      if (await part.exists()) await part.delete();
      rethrow;
    }

    await AppDatabase().insertVideo(Video(
      title: item.title,
      filePath: path,
      thumbnailPath: await _thumbnail(item, path, root, stamp),
      platform: 'gallery',
      duration: item.duration,
      fileSize: item.size,
    ));
  }

  /// Обложка отправителя; если её нет — кадр из самого видео (у mp3 не выйдет).
  Future<String?> _thumbnail(_Item item, String video, String root, int stamp) async {
    try {
      final dir = await Directory('$root/thumbs').create(recursive: true);
      final path = '${dir.path}/thumb_$stamp.jpg';
      if (item.hasThumb) {
        await (await _get('t/${item.index}')).pipe(File(path).openWrite());
        return path;
      }
      return await FlutterVideoThumbnailPlus.thumbnailFile(
          video: video, thumbnailPath: path, imageFormat: ImageFormat.jpeg, maxWidth: 400, quality: 75);
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Приём по Wi-Fi'))),
      body: Column(children: [
        if (_busy) ...[
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(trf('Скачивание {0} из {1}', ['$_current', '$_total'])),
          ),
          LinearProgressIndicator(value: _progress),
        ] else if (_added > 0 && _error == null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(trf('Готово. Добавлено видео: {0}', ['$_added'])),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(children: [
              Text('${tr('Не удалось получить файлы')}\n$_error', textAlign: TextAlign.center),
              TextButton(onPressed: items == null ? _loadList : _download, child: Text(tr('Повторить'))),
            ]),
          ),
        Expanded(
          child: items == null
              ? (_error == null ? const Center(child: CircularProgressIndicator()) : const SizedBox())
              : ListView.builder(
                  itemCount: items.length,
                  itemBuilder: (_, i) {
                    final item = items[i];
                    return CheckboxListTile(
                      value: _selected.contains(item.index),
                      onChanged: _busy
                          ? null
                          : (on) => setState(() {
                                on == true ? _selected.add(item.index) : _selected.remove(item.index);
                              }),
                      secondary: SizedBox(
                        width: 72,
                        child: item.hasThumb
                            ? Image.network('${widget.base.resolve('t/${item.index}')}',
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) => const Icon(Icons.movie_outlined))
                            : const Icon(Icons.movie_outlined),
                      ),
                      title: Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                      subtitle: Text('${(item.size / (1024 * 1024)).toStringAsFixed(1)} MB'),
                    );
                  },
                ),
        ),
        if (items != null && !_busy)
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: ElevatedButton(
                onPressed: _selected.isEmpty ? null : _download,
                child: Text(tr('Скачать выбранные')),
              ),
            ),
          ),
      ]),
    );
  }
}
