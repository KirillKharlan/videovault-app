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
  // Регистр сохраняем: у Instagram/TikTok идентификатор ролика регистрозависим, и если
  // привести ссылку целиком к нижнему регистру, два РАЗНЫХ ролика считались бы одним
  // («уже в библиотеке» — и нужное видео не скачалось бы). Хост уже в нижнем регистре.
  return '$host$path${query.isEmpty ? '' : '?$query'}';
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

/// Чистая ссылка на ОДНО видео YouTube по адресу открытой страницы (в том числе мобильной
/// m.youtube.com и music.youtube.com): watch?v=ID, /shorts/ID, /live/ID, /embed/ID, youtu.be/ID.
/// Плейлист (list=), время (t=), источник перехода и прочие параметры отбрасываются — иначе
/// yt-dlp принял бы ссылку за плейлист. Если страница — не видео (лента, поиск), возвращает null.
String? canonicalYoutubeVideoUrl(String url) {
  final u = Uri.tryParse(url.trim());
  if (u == null || (u.scheme != 'http' && u.scheme != 'https')) return null;
  final host = u.host.toLowerCase();
  final seg = u.pathSegments.where((s) => s.isNotEmpty).toList();
  String? id;
  if (host == 'youtu.be') {
    if (seg.isNotEmpty) id = seg.first;
  } else if (host == 'youtube.com' || host.endsWith('.youtube.com')) {
    if (seg.isNotEmpty && seg.first == 'watch') {
      id = u.queryParameters['v'];
    } else if (seg.length >= 2 && const {'shorts', 'live', 'embed', 'v'}.contains(seg.first)) {
      id = seg[1];
    }
  }
  if (id == null || !RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(id)) return null;
  return 'https://www.youtube.com/watch?v=$id';
}
