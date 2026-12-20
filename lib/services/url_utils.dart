/// Приводит ссылку на видео к "ключу", одинаковому для разных форм одной и
/// той же ссылки (youtu.be/ID, youtube.com/watch?v=ID, shorts/ID, ссылки с
/// трекинговыми параметрами si=, utm_*, igsh= и т.п.) — нужно для детекта
/// дубликатов при скачивании.
String normalizeVideoUrl(String raw) {
  final trimmed = raw.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) return trimmed.toLowerCase();

  final host = uri.host.toLowerCase().replaceFirst(RegExp(r'^(www\.|m\.|music\.)'), '');

  if (host == 'youtu.be' && uri.pathSegments.isNotEmpty) {
    return 'youtube:${uri.pathSegments.first}';
  }
  if (host == 'youtube.com') {
    final v = uri.queryParameters['v'];
    if (v != null && v.isNotEmpty) return 'youtube:$v';
    final segs = uri.pathSegments;
    if (segs.length >= 2 && const {'shorts', 'embed', 'live', 'v'}.contains(segs[0])) {
      return 'youtube:${segs[1]}';
    }
  }

  const trackingExact = {
    'si', 'igsh', 'igshid', 'fbclid', 'feature', 'share_id', 'is_from_webapp',
    'sender_device', 'sender_web_id', 'ref', 'source', '_r', '_t', 'gclid',
  };
  final kept = <String, String>{};
  uri.queryParameters.forEach((k, val) {
    if (k.startsWith('utm_') || trackingExact.contains(k)) return;
    kept[k] = val;
  });
  final sortedKeys = kept.keys.toList()..sort();
  final query = sortedKeys.map((k) => '$k=${kept[k]}').join('&');
  var path = uri.path;
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  return '$host$path${query.isEmpty ? '' : '?$query'}'.toLowerCase();
}

/// Принимаем только обычные веб-ссылки (http/https с адресом сайта). Всё остальное —
/// `file://`, `content://`, ключи командной строки вроде `--exec=…` — не должно
/// доходить до yt-dlp: ссылка передаётся ему аргументом, и строка, начинающаяся с «-»,
/// была бы принята за опцию. Проверяется и в Dart, и в нативном мосте.
bool isSafeWebUrl(String url) {
  if (url.isEmpty || url.length > 4096) return false;
  // В настоящей ссылке нет пробелов и управляющих символов (пробелы по краям обрезают вызывающие).
  if (RegExp(r'[\s\x00-\x1F]').hasMatch(url)) return false;
  final u = Uri.tryParse(url);
  if (u == null || !u.hasAuthority || u.host.isEmpty) return false;
  return u.scheme == 'http' || u.scheme == 'https';
}
