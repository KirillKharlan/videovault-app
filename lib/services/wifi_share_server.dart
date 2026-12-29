import 'dart:convert';
import 'dart:io';
import 'dart:math';
import '../i18n/i18n.dart';

/// Один файл для передачи.
class SharedFile {
  final String path;
  final String name;
  final int size;
  const SharedFile(this.path, this.name, this.size);
}

/// Маленький HTTP-сервер для передачи выбранных видео в браузер другого
/// устройства в той же сети. Отдаёт только файлы из [files] по адресу со
/// случайным токеном; клиентов не из локальной сети не обслуживает.
class WifiShareServer {
  WifiShareServer(this.files);

  final List<SharedFile> files;
  HttpServer? _server;
  final String _token = _randomToken();

  static String _randomToken() {
    const chars = 'abcdefghjkmnpqrstuvwxyz23456789';
    final r = Random.secure();
    return List.generate(10, (_) => chars[r.nextInt(chars.length)]).join();
  }

  static bool _isPrivate(InternetAddress a) {
    final b = a.rawAddress;
    if (b.length != 4) return false;
    return b[0] == 10 ||
        (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
        (b[0] == 192 && b[1] == 168);
  }

  /// Адреса телефона в локальной сети: сначала Wi-Fi и точка доступа.
  /// Мобильная сеть и VPN не подходят.
  static Future<List<String>> localAddresses() async {
    final list = await NetworkInterface.list(type: InternetAddressType.IPv4);
    final wifi = <String>[], other = <String>[];
    for (final i in list) {
      final name = i.name.toLowerCase();
      if (name.startsWith('rmnet') || name.startsWith('tun') || name.startsWith('ccmni')) continue;
      final isWifi = name.startsWith('wlan') || name.startsWith('swlan') || name.startsWith('ap');
      for (final a in i.addresses) {
        if (_isPrivate(a)) (isWifi ? wifi : other).add(a.address);
      }
    }
    return [...wifi, ...other];
  }

  /// Запускает сервер и возвращает порт.
  Future<int> start() async {
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    _server = server;
    server.listen((request) async {
      try {
        await _handle(request);
      } catch (_) {
        // Получатель прервал загрузку или файл удалён — сервер продолжает работу.
        try {
          await request.response.close();
        } catch (_) {}
      }
    });
    return server.port;
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  /// Ссылка для QR-кода: один файл — сразу на скачивание, несколько — страница.
  String url(String host, int port) =>
      'http://$host:$port/$_token/${files.length == 1 ? '0' : ''}';

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final remote = request.connectionInfo?.remoteAddress;
    final seg = request.uri.pathSegments;
    if (remote == null || !_isPrivate(remote) || seg.isEmpty || seg[0] != _token ||
        (request.method != 'GET' && request.method != 'HEAD')) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    final part = seg.length > 1 ? seg[1] : '';
    if (part.isEmpty) {
      response.headers.contentType = ContentType.html;
      response.write(_page());
      await response.close();
      return;
    }
    final index = int.tryParse(part);
    if (index == null || index < 0 || index >= files.length) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    await _sendFile(request, files[index]);
  }

  /// Отдаёт файл, поддерживает докачку (Range: bytes=a-b).
  Future<void> _sendFile(HttpRequest request, SharedFile f) async {
    final response = request.response;
    final file = File(f.path);
    final length = await file.length();
    var start = 0;
    var end = length - 1;
    final range = RegExp(r'^bytes=(\d+)-(\d*)$')
        .firstMatch(request.headers.value(HttpHeaders.rangeHeader) ?? '');
    if (range != null) {
      start = int.parse(range.group(1)!);
      final to = int.tryParse(range.group(2)!);
      if (to != null && to < end) end = to;
      if (start > end) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        await response.close();
        return;
      }
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$length');
    }
    response.headers
      ..set(HttpHeaders.contentTypeHeader, 'application/octet-stream')
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set('content-disposition',
          "attachment; filename*=UTF-8''${Uri.encodeComponent(f.name)}");
    response.contentLength = end - start + 1;
    if (request.method == 'GET') {
      await response.addStream(file.openRead(start, end + 1));
    }
    await response.close();
  }

  String _page() {
    const esc = HtmlEscape();
    final items = StringBuffer();
    for (var i = 0; i < files.length; i++) {
      final mb = (files[i].size / (1024 * 1024)).toStringAsFixed(1);
      items.write('<li><a class="f" href="$i" download>${esc.convert(files[i].name)}</a> '
          '<small>$mb MB</small></li>');
    }
    return '''<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>VideoVault</title>
<style>body{font-family:sans-serif;margin:20px;background:#111;color:#eee}
a{color:#b9a3ff}li{margin:14px 0;word-break:break-word}
button{font-size:18px;padding:14px;width:100%;border:0;border-radius:10px;background:#7c4dff;color:#fff}</style>
</head><body><h2>VideoVault</h2>
<button id="all">${esc.convert(tr('Скачать все'))}</button><ul>$items</ul>
<script>document.getElementById('all').onclick=function(){
document.querySelectorAll('a.f').forEach(function(a,i){setTimeout(function(){a.click()},i*1500)})}</script>
</body></html>''';
  }
}
