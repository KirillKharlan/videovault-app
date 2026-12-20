import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import '../models/database.dart';
import 'download_manager.dart';
import 'settings_service.dart';
import 'url_utils.dart';
import '../i18n/i18n.dart';

// ── Безопасный разбор данных из файла копии ──────────────────────────────
// Файл копии — чужой ввод (его могли править руками или принести из другого
// места), поэтому ни одно значение нельзя приводить через `as`: неверный тип
// должен означать «поле пропущено», а не падение посреди восстановления.

String? _str(Object? v) => v is String ? v : null;

int? _int(Object? v) {
  if (v is int) return v;
  if (v is double && v.isFinite) return v.toInt();
  return null;
}

bool? _bool(Object? v) => v is bool ? v : null;

Map<String, dynamic>? _map(Object? v) => v is Map ? v.cast<String, dynamic>() : null;

/// Итог создания резервной копии.
class BackupCreated {
  final String path;
  final int videos;
  final int albums;
  /// Видео без ссылки-источника (например, импорт из галереи) — восстановить
  /// их по копии нельзя, в неё они не попадают.
  final int skippedNoUrl;
  const BackupCreated(this.path, this.videos, this.albums, this.skippedNoUrl);
}

/// Что найдено в выбранной копии и как это соотносится с библиотекой на телефоне.
class BackupPreview {
  final Map<String, dynamic> data;
  /// Видео из копии, которые уже есть на телефоне (по ссылке): пара «запись копии → id в БД».
  final List<MapEntry<Map<String, dynamic>, int>> existing;
  /// Видео из копии, которых на телефоне нет (их можно скачать заново).
  final List<Map<String, dynamic>> missing;
  final int albumCount;
  /// Записи, которые пришлось пропустить: повреждённые, с небезопасной ссылкой
  /// или повторяющиеся в самой копии.
  final int skipped;
  const BackupPreview({
    required this.data,
    required this.existing,
    required this.missing,
    required this.albumCount,
    this.skipped = 0,
  });
}

class BackupRestored {
  final int appliedToExisting;
  final int queuedDownloads;
  final int albumsCreated;
  final int skipped;
  const BackupRestored(this.appliedToExisting, this.queuedDownloads, this.albumsCreated,
      [this.skipped = 0]);
}

// ── Отчёт о скачивании недостающих видео ─────────────────────────────────

enum RestoreItemStatus { queued, done, failed, interrupted }

class RestoreItem {
  final Map<String, dynamic> entry;
  RestoreItemStatus status;
  String? error;
  RestoreItem(this.entry, this.status, [this.error]);

  String get url => _str(entry['url']) ?? '';
  String get title {
    final t = _str(entry['title']);
    return (t == null || t.trim().isEmpty) ? url : t;
  }

  String? get uploader {
    final u = _str(entry['uploader']);
    return (u == null || u.trim().isEmpty) ? null : u;
  }

  Map<String, dynamic> toJson() => {'entry': entry, 'status': status.name, 'error': error};

  static RestoreItem? fromJson(Object? raw) {
    final m = _map(raw);
    final entry = _map(m?['entry']);
    if (m == null || entry == null) return null;
    final status = RestoreItemStatus.values.firstWhere(
        (s) => s.name == m['status'], orElse: () => RestoreItemStatus.interrupted);
    return RestoreItem(entry, status, _str(m['error']));
  }
}

/// Что стало с видео, которые «Восстановить» поставило на скачивание. Очередь загрузок
/// живёт только в памяти, поэтому отчёт хранится в файле: после закрытия приложения
/// видно, что не скачалось и почему, и это можно запустить повторно.
class RestoreReport extends ChangeNotifier {
  RestoreReport._();
  static final RestoreReport instance = RestoreReport._();

  /// Альбомы из копии — нужны, чтобы при повторе вернуть видео в нужные альбомы.
  List<dynamic> albums = [];
  final List<RestoreItem> items = [];
  bool _loaded = false;

  int count(RestoreItemStatus s) => items.where((i) => i.status == s).length;
  int get done => count(RestoreItemStatus.done);
  int get pending => count(RestoreItemStatus.queued);
  List<RestoreItem> get problems => [
        for (final i in items)
          if (i.status == RestoreItemStatus.failed || i.status == RestoreItemStatus.interrupted) i
      ];

  Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/restore_report.json');
  }

  /// Вызывается при запуске приложения. Всё, что было «в очереди», после перезапуска
  /// уже не качается — помечаем как прерванное, чтобы человек мог продолжить.
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final f = await _file();
      if (!await f.exists()) return;
      final json = _map(jsonDecode(await f.readAsString()));
      if (json == null) return;
      albums = json['albums'] is List ? List<dynamic>.of(json['albums'] as List) : [];
      items.clear();
      final raw = json['items'];
      if (raw is List) {
        for (final r in raw) {
          final item = RestoreItem.fromJson(r);
          if (item == null) continue;
          if (item.status == RestoreItemStatus.queued) item.status = RestoreItemStatus.interrupted;
          items.add(item);
        }
      }
      await _save();
      notifyListeners();
    } catch (_) {
      // Повреждённый отчёт — не повод ронять приложение.
    }
  }

  // Записи идут строго по очереди и через временный файл с переименованием: параллельные
  // записи могли перезаписать друг друга старыми данными, а закрытие приложения посреди
  // записи — оставить обрезанный файл.
  Future<void> _saveChain = Future.value();

  /// Дожидается завершения всех поставленных записей отчёта.
  Future<void> flush() => _saveChain;

  Future<void> _save() {
    // Снимок состояния берём сразу, а не к моменту, когда дойдёт очередь.
    final snapshot = items.isEmpty
        ? null
        : jsonEncode({
            'albums': albums,
            'items': [for (final i in items) i.toJson()],
          });
    return _saveChain = _saveChain.then((_) => _write(snapshot)).catchError((_) {});
  }

  Future<void> _write(String? snapshot) async {
    final f = await _file();
    if (snapshot == null) {
      if (await f.exists()) await f.delete();
      return;
    }
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(snapshot, flush: true);
    await tmp.rename(f.path);
  }

  void start(List<dynamic> backupAlbums, List<RestoreItem> newItems) {
    albums = backupAlbums;
    items
      ..clear()
      ..addAll(newItems);
    _save();
    notifyListeners();
  }

  void mark(RestoreItem item, RestoreItemStatus status, [String? error]) {
    item.status = status;
    item.error = error;
    _save();
    notifyListeners();
  }

  /// «В очереди», которых уже нет в очереди загрузок (пользователь отменил) — прерваны.
  void refreshStale(Set<String> urlsInQueue) {
    var changed = false;
    for (final i in items) {
      if (i.status == RestoreItemStatus.queued && !urlsInQueue.contains(i.url)) {
        i.status = RestoreItemStatus.interrupted;
        changed = true;
      }
    }
    if (changed) {
      _save();
      notifyListeners();
    }
  }

  void clear() {
    items.clear();
    albums = [];
    _save();
    notifyListeners();
  }
}

// ── Сопоставление альбомов копии с альбомами на телефоне ─────────────────

class _AlbumPlan {
  /// id альбома в копии → id альбома на телефоне.
  final Map<int, int> byBackupId = {};
  /// Для копий старого формата (без id): название → id (первый одноимённый).
  final Map<String, int> byName = {};
  int created = 0;

  int? resolve(Map<String, dynamic> ref) {
    final id = _int(ref['albumId']);
    if (id != null && byBackupId.containsKey(id)) return byBackupId[id];
    final name = _str(ref['album']);
    return name == null ? null : byName[name];
  }
}

/// Резервная копия библиотеки в JSON: альбомы (название, иконка, цвет), порядок
/// видео в альбомах, диапазоны повтора, пропуски, названия, главы, настройки.
///
/// ВАЖНО: сами видеофайлы в копию НЕ входят (они лежат в приватной папке
/// приложения). Видео в копии записаны ссылкой на источник — при восстановлении
/// те, что уже есть на телефоне, получают обратно альбомы/порядок/диапазоны, а
/// недостающие можно скачать заново.
///
/// Формат версии 1; поля `id`/`albumId` у альбомов добавлены позже и необязательны
/// (старые копии читаются, но одноимённые альбомы в них не различить).
class BackupService {
  BackupService._();
  static final BackupService instance = BackupService._();

  static const String format = 'videovault-backup';
  static const int version = 1;
  static const int _maxFileBytes = 50 * 1024 * 1024;

  final _db = AppDatabase();

  // ── Создание ──────────────────────────────────────────────────────────

  Future<BackupCreated> createBackupFile() async {
    // По возрасту: старые альбомы первыми. Восстановление идёт в этом же порядке, и
    // одноимённые альбомы попадают на свои места при любом числе повторных запусков.
    final albums = (await _db.getAlbums())..sort((a, b) => (a.id ?? 0).compareTo(b.id ?? 0));
    final albumById = {for (final a in albums) if (a.id != null) a.id!: a};
    final membershipRows = await _db.getAlbumVideoRows();
    final videos = await _db.getAllVideos();

    final memberships = <int, List<Map<String, dynamic>>>{};
    for (final row in membershipRows) {
      final album = albumById[row['album_id']];
      if (album == null) continue;
      memberships.putIfAbsent(row['video_id'] as int, () => []).add({
        'albumId': album.id,
        'album': album.name,
        'position': row['position'],
      });
    }

    final entries = <Map<String, dynamic>>[];
    var skipped = 0;
    for (final v in videos) {
      final url = v.sourceUrl;
      if (v.id == null || url == null || url.isEmpty) {
        skipped++;
        continue;
      }
      final ranges = await _db.getRangesForVideo(v.id!);
      final skips = await _db.getSkipsForVideo(v.id!);
      entries.add({
        'url': url,
        'title': v.title,
        'platform': v.platform,
        'duration': v.duration,
        'uploader': v.uploader,
        'letterbox': v.letterboxLandscape,
        'chapters': v.chapters,
        'albums': memberships[v.id] ?? const [],
        'ranges': [
          for (final r in ranges)
            {
              'label': r.label,
              'startMs': r.startMs,
              'endMs': r.endMs,
              'isDefault': r.isDefault,
              'endBehavior': r.endBehavior,
            }
        ],
        'skips': [
          for (final s in skips) {'startMs': s.startMs, 'endMs': s.endMs}
        ],
      });
    }

    final settings = SettingsService.instance;
    final data = {
      'format': format,
      'version': version,
      'createdAt': DateTime.now().toIso8601String(),
      'albums': [
        for (final a in albums) {'id': a.id, 'name': a.name, 'icon': a.icon, 'color': a.color}
      ],
      'videos': entries,
      'settings': {
        'homeSort': settings.homeSort,
        'defaultQuality': settings.defaultQuality,
        'sponsorBlock': settings.sponsorBlock,
        'playbackMode': settings.mode.name,
      },
    };

    final dir = await getTemporaryDirectory();
    final d = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final file = File('${dir.path}/videovault-backup-${d.year}-${two(d.month)}-${two(d.day)}.json');
    await file.writeAsString(const JsonEncoder.withIndent('  ').convert(data), flush: true);
    return BackupCreated(file.path, entries.length, albums.length, skipped);
  }

  // ── Разбор выбранной копии ────────────────────────────────────────────

  Future<BackupPreview> preview(String path) async {
    final file = File(path);
    if (await file.length() > _maxFileBytes) {
      throw Exception(tr('Это не резервная копия VideoVault'));
    }
    final dynamic json;
    try {
      json = jsonDecode(await file.readAsString());
    } catch (_) {
      throw Exception(tr('Это не резервная копия VideoVault (файл не читается как JSON)'));
    }
    if (json is! Map || json['format'] != format) {
      throw Exception(tr('Это не резервная копия VideoVault'));
    }
    final fileVersion = _int(json['version']) ?? 0;
    if (fileVersion > version) {
      throw Exception(tr('Копия создана более новой версией приложения — обновите VideoVault'));
    }
    final data = json.cast<String, dynamic>();

    // Библиотеку читаем один раз и ищем по готовому словарю: раньше на каждую запись
    // копии перечитывалась вся таблица видео.
    final localByUrl = <String, int>{};
    for (final v in await _db.getAllVideos()) {
      final src = v.sourceUrl;
      if (v.id == null || src == null || src.isEmpty) continue;
      localByUrl.putIfAbsent(normalizeVideoUrl(src), () => v.id!);
    }

    final existing = <MapEntry<Map<String, dynamic>, int>>[];
    final missing = <Map<String, dynamic>>[];
    final seen = <String>{};
    var skipped = 0;
    final rawVideos = data['videos'];
    if (rawVideos is List) {
      for (final raw in rawVideos) {
        final entry = _map(raw);
        final url = _str(entry?['url'])?.trim() ?? '';
        if (entry == null || !isSafeWebUrl(url)) {
          skipped++;
          continue;
        }
        final key = normalizeVideoUrl(url);
        if (!seen.add(key)) {
          skipped++; // одно и то же видео дважды в самой копии
          continue;
        }
        final localId = localByUrl[key];
        if (localId != null) {
          existing.add(MapEntry(entry, localId));
        } else {
          missing.add(entry);
        }
      }
    }
    final albumsRaw = data['albums'];
    return BackupPreview(
      data: data,
      existing: existing,
      missing: missing,
      albumCount: albumsRaw is List ? albumsRaw.length : 0,
      skipped: skipped,
    );
  }

  // ── Восстановление ────────────────────────────────────────────────────

  /// Всё, что меняет библиотеку, выполняется одной транзакцией: при сбое откатывается
  /// целиком, и копию можно применить ещё раз с чистого места. Настройки и очередь
  /// скачивания трогаются только после успешной записи в базу.
  Future<BackupRestored> restore(BackupPreview preview, {required bool redownloadMissing}) async {
    final backupAlbums = preview.data['albums'] is List
        ? List<dynamic>.of(preview.data['albums'] as List)
        : <dynamic>[];

    late _AlbumPlan plan;
    await DBChangeNotifier.instance.batch(() => _db.runInTransaction(() async {
          plan = await _planAlbums(backupAlbums);
          for (final pair in preview.existing) {
            await _applyMetadata(pair.value, pair.key, plan, restoreLetterbox: false);
          }
        }));

    await _applySettings(preview.data['settings']);

    var queued = 0;
    if (redownloadMissing && preview.missing.isNotEmpty) {
      final items = [for (final e in preview.missing) RestoreItem(e, RestoreItemStatus.queued)];
      RestoreReport.instance.start(backupAlbums, items);
      for (final item in items) {
        _enqueue(item, plan);
        queued++;
      }
    }
    return BackupRestored(preview.existing.length, queued, plan.created, preview.skipped);
  }

  /// Продолжить скачивание того, что не скачалось или прервалось при закрытии приложения.
  Future<int> resumeRestore() async {
    final report = RestoreReport.instance;
    final todo = report.problems;
    if (todo.isEmpty) return 0;
    late _AlbumPlan plan;
    await DBChangeNotifier.instance.batch(() => _db.runInTransaction(() async {
          plan = await _planAlbums(report.albums);
        }));
    for (final item in todo) {
      report.mark(item, RestoreItemStatus.queued);
      _enqueue(item, plan);
    }
    return todo.length;
  }

  void _enqueue(RestoreItem item, _AlbumPlan plan) {
    final entry = item.entry;
    final refs = _albumRefs(entry);
    final firstAlbumId = refs.isEmpty ? null : plan.resolve(refs.first);
    final firstAlbumName = refs.isEmpty ? null : _str(refs.first['album']);
    final quality = SettingsService.instance.defaultQuality ?? 'best';
    final title = _str(entry['title']);
    DownloadManager.instance.enqueue(
      url: item.url,
      quality: quality,
      albumId: firstAlbumId,
      albumName: firstAlbumName,
      // Название из копии (в том числе переименованное пользователем).
      customTitle: (title == null || title.trim().isEmpty) ? null : title,
      onDone: (video) async {
        try {
          if (video.id != null) {
            await DBChangeNotifier.instance.batch(() => _db.runInTransaction(
                () => _applyMetadata(video.id!, entry, plan, restoreLetterbox: true)));
          }
          RestoreReport.instance.mark(item, RestoreItemStatus.done);
        } catch (e) {
          RestoreReport.instance.mark(item, RestoreItemStatus.failed,
              trf('Скачано, но не удалось вернуть альбомы и диапазоны: {0}', [e]));
        }
      },
      onError: (e) => RestoreReport.instance.mark(item, RestoreItemStatus.failed, _reason(e)),
    );
  }

  static String _reason(Object e) {
    var s = e.toString().replaceFirst('Exception: ', '').trim();
    final nl = s.indexOf('\n');
    if (nl > 0) s = s.substring(0, nl);
    return s.length > 300 ? '${s.substring(0, 300)}…' : s;
  }

  Future<void> _applySettings(Object? raw) async {
    final settings = _map(raw);
    if (settings == null) return;
    final s = SettingsService.instance;
    final sort = _str(settings['homeSort']);
    if (sort != null) await s.setHomeSort(sort);
    if (settings.containsKey('defaultQuality')) {
      await s.setDefaultQuality(_str(settings['defaultQuality']));
    }
    final sb = _bool(settings['sponsorBlock']);
    if (sb != null) await s.setSponsorBlock(sb);
    final mode = settings['playbackMode'];
    if (mode == 'music' || mode == 'video') {
      await s.setMode(mode == 'music' ? PlaybackMode.music : PlaybackMode.video);
    }
  }

  /// Находит для каждого альбома копии подходящий альбом на телефоне или создаёт его.
  /// Одноимённые альбомы не склеиваются: каждый «занимает» свой (по порядку создания),
  /// поэтому повторное восстановление попадает в те же альбомы и ничего не дублирует.
  Future<_AlbumPlan> _planAlbums(List<dynamic> backupAlbums) async {
    final plan = _AlbumPlan();
    final local = (await _db.getAlbums())..sort((a, b) => (a.id ?? 0).compareTo(b.id ?? 0));
    final claimed = <int>{};
    for (final raw in backupAlbums) {
      final m = _map(raw);
      final name = _str(m?['name'])?.trim() ?? '';
      if (m == null || name.isEmpty) continue;
      Album? match;
      for (final a in local) {
        if (a.id != null && a.name == name && !claimed.contains(a.id)) {
          match = a;
          break;
        }
      }
      final int localId;
      if (match != null) {
        localId = match.id!;
      } else {
        localId = await _db.insertAlbum(Album(name: name, icon: _str(m['icon']), color: _int(m['color'])));
        plan.created++;
      }
      claimed.add(localId);
      final backupId = _int(m['id']);
      if (backupId != null) plan.byBackupId[backupId] = localId;
      plan.byName.putIfAbsent(name, () => localId);
    }
    return plan;
  }

  List<Map<String, dynamic>> _albumRefs(Map<String, dynamic> entry) {
    final raw = entry['albums'];
    if (raw is! List) return const [];
    return [
      for (final a in raw)
        if (_map(a) != null && (_str(_map(a)!['album']) ?? '').isNotEmpty) _map(a)!,
    ];
  }

  Future<void> _applyMetadata(
    int videoId,
    Map<String, dynamic> entry,
    _AlbumPlan plan, {
    required bool restoreLetterbox,
  }) async {
    // Альбомы и позиции.
    for (final ref in _albumRefs(entry)) {
      final albumId = plan.resolve(ref);
      if (albumId == null) continue;
      await _db.addVideoToAlbumAt(albumId, videoId, _int(ref['position']));
    }
    // Рамка для вертикальных видео — только для заново скачанных (у уже имеющихся
    // свой флаг, который пользователь мог поменять после создания копии).
    if (restoreLetterbox && _bool(entry['letterbox']) == true) {
      await _db.updateVideoLetterbox(videoId, true);
    }
    // Диапазоны повтора (без дублей по границам).
    final rangesRaw = entry['ranges'];
    if (rangesRaw is List) {
      final current = await _db.getRangesForVideo(videoId);
      var hasDefault = current.any((r) => r.isDefault);
      for (final raw in rangesRaw) {
        final r = _map(raw);
        final start = _int(r?['startMs']);
        final end = _int(r?['endMs']);
        if (r == null || start == null || end == null || start < 0 || end <= start) continue;
        final dup = current.any((c) => (c.startMs - start).abs() < 500 && (c.endMs - end).abs() < 500);
        if (dup) continue;
        final makeDefault = _bool(r['isDefault']) == true && !hasDefault;
        if (makeDefault) hasDefault = true;
        await _db.createRange(RepeatRange(
          videoId: videoId,
          label: _str(r['label']) ?? tr('Диапазон'),
          startMs: start,
          endMs: end,
          isDefault: makeDefault,
          endBehavior: _str(r['endBehavior']) ?? 'loop',
        ));
      }
    }
    // Пропуски.
    final skipsRaw = entry['skips'];
    if (skipsRaw is List) {
      final current = await _db.getSkipsForVideo(videoId);
      for (final raw in skipsRaw) {
        final s = _map(raw);
        final start = _int(s?['startMs']);
        final end = _int(s?['endMs']);
        if (s == null || start == null || end == null || start < 0 || end <= start) continue;
        final dup = current.any((c) => (c.startMs - start).abs() < 500 && (c.endMs - end).abs() < 500);
        if (!dup) await _db.createSkip(SkipSegment(videoId: videoId, startMs: start, endMs: end));
      }
    }
  }
}
