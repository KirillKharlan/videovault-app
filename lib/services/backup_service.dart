import 'dart:convert';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import '../models/database.dart';
import 'download_manager.dart';
import 'settings_service.dart';
import '../i18n/i18n.dart';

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
  const BackupPreview({
    required this.data,
    required this.existing,
    required this.missing,
    required this.albumCount,
  });
}

class BackupRestored {
  final int appliedToExisting;
  final int queuedDownloads;
  final int albumsCreated;
  const BackupRestored(this.appliedToExisting, this.queuedDownloads, this.albumsCreated);
}

/// Резервная копия библиотеки в JSON: альбомы (название, иконка, цвет), порядок
/// видео в альбомах, диапазоны повтора, пропуски, названия, главы, настройки.
///
/// ВАЖНО: сами видеофайлы в копию НЕ входят (они лежат в приватной папке
/// приложения). Видео в копии записаны ссылкой на источник — при восстановлении
/// те, что уже есть на телефоне, получают обратно альбомы/порядок/диапазоны, а
/// недостающие можно скачать заново.
class BackupService {
  BackupService._();
  static final BackupService instance = BackupService._();

  static const String format = 'videovault-backup';
  static const int version = 1;

  final _db = AppDatabase();

  // ── Создание ──────────────────────────────────────────────────────────

  Future<BackupCreated> createBackupFile() async {
    final albums = await _db.getAlbums();
    final albumById = {for (final a in albums) if (a.id != null) a.id!: a};
    final membershipRows = await _db.getAlbumVideoRows();
    final videos = await _db.getAllVideos();

    final memberships = <int, List<Map<String, dynamic>>>{};
    for (final row in membershipRows) {
      final album = albumById[row['album_id']];
      if (album == null) continue;
      memberships.putIfAbsent(row['video_id'] as int, () => []).add({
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
        for (final a in albums) {'name': a.name, 'icon': a.icon, 'color': a.color}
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
    await file.writeAsString(const JsonEncoder.withIndent('  ').convert(data));
    return BackupCreated(file.path, entries.length, albums.length, skipped);
  }

  // ── Разбор выбранной копии ────────────────────────────────────────────

  Future<BackupPreview> preview(String path) async {
    final dynamic json;
    try {
      json = jsonDecode(await File(path).readAsString());
    } catch (_) {
      throw Exception(tr('Это не резервная копия VideoVault (файл не читается как JSON)'));
    }
    if (json is! Map || json['format'] != format) {
      throw Exception(tr('Это не резервная копия VideoVault'));
    }
    final fileVersion = (json['version'] as num?)?.toInt() ?? 0;
    if (fileVersion > version) {
      throw Exception(tr('Копия создана более новой версией приложения — обновите VideoVault'));
    }
    final data = json.cast<String, dynamic>();
    final existing = <MapEntry<Map<String, dynamic>, int>>[];
    final missing = <Map<String, dynamic>>[];
    final rawVideos = data['videos'];
    if (rawVideos is List) {
      for (final raw in rawVideos) {
        if (raw is! Map) continue;
        final entry = raw.cast<String, dynamic>();
        final url = (entry['url'] ?? '').toString();
        if (url.isEmpty) continue;
        final local = await _db.findVideoBySourceUrl(url);
        if (local?.id != null) {
          existing.add(MapEntry(entry, local!.id!));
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
    );
  }

  // ── Восстановление ────────────────────────────────────────────────────

  Future<BackupRestored> restore(BackupPreview preview, {required bool redownloadMissing}) async {
    // 1. Альбомы по названию: существующие не трогаем, недостающие создаём.
    final albumIdByName = <String, int>{
      for (final a in await _db.getAlbums()) if (a.id != null) a.name: a.id!,
    };
    var created = 0;
    final albumsRaw = preview.data['albums'];
    if (albumsRaw is List) {
      for (final raw in albumsRaw) {
        if (raw is! Map) continue;
        final name = (raw['name'] ?? '').toString();
        if (name.isEmpty || albumIdByName.containsKey(name)) continue;
        final id = await _db.insertAlbum(Album(
          name: name,
          icon: raw['icon'] as String?,
          color: (raw['color'] as num?)?.toInt(),
        ));
        albumIdByName[name] = id;
        created++;
      }
    }

    // 2. Видео, которые уже есть на телефоне: возвращаем альбомы, порядок, диапазоны, пропуски.
    for (final pair in preview.existing) {
      await _applyMetadata(pair.value, pair.key, albumIdByName);
    }

    // 3. Настройки.
    final settings = preview.data['settings'];
    if (settings is Map) {
      final s = SettingsService.instance;
      final sort = settings['homeSort'];
      if (sort is String) await s.setHomeSort(sort);
      if (settings.containsKey('defaultQuality')) {
        final q = settings['defaultQuality'];
        await s.setDefaultQuality(q is String ? q : null);
      }
      if (settings['sponsorBlock'] is bool) await s.setSponsorBlock(settings['sponsorBlock'] as bool);
      final mode = settings['playbackMode'];
      if (mode == 'music' || mode == 'video') {
        await s.setMode(mode == 'music' ? PlaybackMode.music : PlaybackMode.video);
      }
    }

    // 4. Недостающие видео — в очередь скачивания; метаданные вернутся по готовности.
    var queued = 0;
    if (redownloadMissing) {
      final preset = SettingsService.instance.defaultQuality;
      final quality = preset ?? 'best';
      for (final entry in preview.missing) {
        final names = _albumNames(entry);
        final firstAlbumId = names.isEmpty ? null : albumIdByName[names.first];
        DownloadManager.instance.enqueue(
          url: (entry['url'] ?? '').toString(),
          quality: quality,
          albumId: firstAlbumId,
          albumName: names.isEmpty ? null : names.first,
          // Название из копии (в том числе переименованное пользователем).
          customTitle: (entry['title'] ?? '').toString().isEmpty ? null : entry['title'].toString(),
          onDone: (video) {
            if (video.id != null) _applyMetadata(video.id!, entry, albumIdByName);
          },
        );
        queued++;
      }
    }
    return BackupRestored(preview.existing.length, queued, created);
  }

  List<String> _albumNames(Map<String, dynamic> entry) {
    final raw = entry['albums'];
    if (raw is! List) return const [];
    return [
      for (final a in raw)
        if (a is Map && (a['album'] ?? '').toString().isNotEmpty) a['album'].toString(),
    ];
  }

  Future<void> _applyMetadata(
      int videoId, Map<String, dynamic> entry, Map<String, int> albumIdByName) async {
    // Альбомы и позиции.
    final albumsRaw = entry['albums'];
    if (albumsRaw is List) {
      for (final a in albumsRaw) {
        if (a is! Map) continue;
        final albumId = albumIdByName[(a['album'] ?? '').toString()];
        if (albumId == null) continue;
        await _db.addVideoToAlbumAt(albumId, videoId, (a['position'] as num?)?.toInt());
      }
    }
    // Диапазоны повтора (без дублей по границам).
    final rangesRaw = entry['ranges'];
    if (rangesRaw is List) {
      final current = await _db.getRangesForVideo(videoId);
      var hasDefault = current.any((r) => r.isDefault);
      for (final r in rangesRaw) {
        if (r is! Map) continue;
        final start = (r['startMs'] as num?)?.toInt();
        final end = (r['endMs'] as num?)?.toInt();
        if (start == null || end == null || end <= start) continue;
        final dup = current.any((c) => (c.startMs - start).abs() < 500 && (c.endMs - end).abs() < 500);
        if (dup) continue;
        final makeDefault = r['isDefault'] == true && !hasDefault;
        if (makeDefault) hasDefault = true;
        await _db.createRange(RepeatRange(
          videoId: videoId,
          label: (r['label'] ?? tr('Диапазон')).toString(),
          startMs: start,
          endMs: end,
          isDefault: makeDefault,
          endBehavior: (r['endBehavior'] ?? 'loop').toString(),
        ));
      }
    }
    // Пропуски.
    final skipsRaw = entry['skips'];
    if (skipsRaw is List) {
      final current = await _db.getSkipsForVideo(videoId);
      for (final s in skipsRaw) {
        if (s is! Map) continue;
        final start = (s['startMs'] as num?)?.toInt();
        final end = (s['endMs'] as num?)?.toInt();
        if (start == null || end == null || end <= start) continue;
        final dup = current.any((c) => (c.startMs - start).abs() < 500 && (c.endMs - end).abs() < 500);
        if (!dup) await _db.createSkip(SkipSegment(videoId: videoId, startMs: start, endMs: end));
      }
    }
  }
}
