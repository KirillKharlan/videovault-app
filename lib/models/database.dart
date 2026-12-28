import 'dart:async';
import 'dart:convert';
import '../services/url_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';

// ─── Reactive change notifier ────────────────────────────────────────────────
//
// Любой экран может подписаться на DBChangeNotifier.instance и автоматически
// перезагружать данные при любом изменении БД (добавили видео на другой
// вкладке — список на "Videos" сам обновится, без ручной кнопки Refresh).
class DBChangeNotifier extends ChangeNotifier {
  DBChangeNotifier._internal();
  static final DBChangeNotifier instance = DBChangeNotifier._internal();

  int _suspended = 0;
  bool _pending = false;

  Timer? _window;
  bool _trailing = false;

  void bump() {
    if (_suspended > 0) {
      _pending = true; // отложено до конца batch()
      return;
    }
    _emit();
  }

  /// Первое изменение рассылается сразу (отклик без задержки), а серия изменений подряд
  /// в течение 120 мс схлопывается в одну дополнительную рассылку в конце окна: каждая
  /// рассылка заставляет все открытые списки целиком перечитать базу.
  void _emit() {
    if (_window != null) {
      _trailing = true;
      return;
    }
    notifyListeners();
    _window = Timer(const Duration(milliseconds: 120), () {
      _window = null;
      if (_trailing) {
        _trailing = false;
        _emit();
      }
    });
  }

  /// Выполняет [body], не рассылая уведомления на каждое изменение, а один раз —
  /// в конце. Нужен массовым операциям (восстановление из копии): иначе каждый
  /// из сотен вызовов заставлял бы все списки целиком перечитывать базу.
  Future<T> batch<T>(Future<T> Function() body) async {
    _suspended++;
    try {
      return await body();
    } finally {
      _suspended--;
      if (_suspended == 0 && _pending) {
        _pending = false;
        _emit();
      }
    }
  }
}

// ─── Models ──────────────────────────────────────────────────────────────────

class Album {
  final int? id;
  final String name;
  final String? coverPath;
  final DateTime createdAt;
  /// Ключ значка из models/album_style.dart (null = стандартная папка).
  final String? icon;
  /// Цвет значка, ARGB (null = фирменный фиолетовый).
  final int? color;

  Album({
    this.id,
    required this.name,
    this.coverPath,
    DateTime? createdAt,
    this.icon,
    this.color,
  }) : createdAt = createdAt ?? DateTime.now();

  Map<String, dynamic> toMap() => {
        'id': id,
        'name': name,
        'cover_path': coverPath,
        'created_at': createdAt.millisecondsSinceEpoch,
        'icon': icon,
        'color': color,
      };

  factory Album.fromMap(Map<String, dynamic> m) => Album(
        id: m['id'],
        name: m['name'],
        coverPath: m['cover_path'],
        createdAt: DateTime.fromMillisecondsSinceEpoch(m['created_at']),
        icon: m['icon'] as String?,
        color: (m['color'] as num?)?.toInt(),
      );

  Album copyWith({int? id, String? name, String? coverPath, String? icon, int? color}) => Album(
        id: id ?? this.id,
        name: name ?? this.name,
        coverPath: coverPath ?? this.coverPath,
        createdAt: createdAt,
        icon: icon ?? this.icon,
        color: color ?? this.color,
      );
}

/// Глава видео (из yt-dlp): начало/конец в секундах и название.
class VideoChapter {
  final double start;
  final double end;
  final String title;
  const VideoChapter({required this.start, required this.end, required this.title});

  Map<String, dynamic> toJson() => {'s': start, 'e': end, 't': title};

  static List<VideoChapter> decodeList(String? json) {
    if (json == null || json.isEmpty) return const [];
    try {
      final raw = jsonDecode(json);
      if (raw is! List) return const [];
      return [
        for (final c in raw)
          if (c is Map)
            VideoChapter(
              start: (c['s'] as num?)?.toDouble() ?? 0,
              end: (c['e'] as num?)?.toDouble() ?? 0,
              title: (c['t'] ?? '').toString(),
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  static String? encodeList(List<VideoChapter> chapters) =>
      chapters.isEmpty ? null : jsonEncode([for (final c in chapters) c.toJson()]);
}

/// Видео, удаление которых ещё можно отменить (плашка «Отменить», см.
/// services/pending_deletes.dart): запросы списков их не возвращают.
final Set<int> kHiddenVideoIds = <int>{};

class Video {
  final int? id;
  final String title;
  final String filePath;
  final String? thumbnailPath;
  final String? sourceUrl;
  final String? platform;
  final int duration;      // секунды
  final int fileSize;      // байты
  final int? albumId;
  final bool letterboxLandscape; // вертикальное видео показывать в горизонтальной рамке с полосами
  final int lastPositionMs; // где остановились в прошлый раз (для "продолжить просмотр")
  final DateTime addedAt;
  final String? uploader;   // автор/канал/исполнитель (из yt-dlp; у старых видео null)
  final int? lastPlayedAt;  // когда последний раз смотрели (мс с эпохи)
  final String? chapters;   // главы видео: JSON [{s,e,t}] (секунды/название) или null

  Video({
    this.id,
    required this.title,
    required this.filePath,
    this.thumbnailPath,
    this.sourceUrl,
    this.platform,
    this.duration = 0,
    this.fileSize = 0,
    this.albumId,
    this.letterboxLandscape = false,
    this.lastPositionMs = 0,
    DateTime? addedAt,
    this.uploader,
    this.lastPlayedAt,
    this.chapters,
  }) : addedAt = addedAt ?? DateTime.now();

  /// Главы (из поля chapters); пусто, если у видео их нет.
  List<VideoChapter> get chapterList => VideoChapter.decodeList(chapters);

  Map<String, dynamic> toMap() => {
        'id': id,
        'title': title,
        'file_path': filePath,
        'thumbnail_path': thumbnailPath,
        'source_url': sourceUrl,
        'platform': platform,
        'duration': duration,
        'file_size': fileSize,
        'album_id': albumId,
        'letterbox_landscape': letterboxLandscape ? 1 : 0,
        'last_position_ms': lastPositionMs,
        'added_at': addedAt.millisecondsSinceEpoch,
        'uploader': uploader,
        'last_played_at': lastPlayedAt,
        'chapters': chapters,
      };

  factory Video.fromMap(Map<String, dynamic> m) => Video(
        id: m['id'],
        title: m['title'],
        filePath: m['file_path'],
        thumbnailPath: m['thumbnail_path'],
        sourceUrl: m['source_url'],
        platform: m['platform'],
        duration: m['duration'] ?? 0,
        fileSize: m['file_size'] ?? 0,
        albumId: m['album_id'],
        letterboxLandscape: (m['letterbox_landscape'] ?? 0) == 1,
        lastPositionMs: m['last_position_ms'] ?? 0,
        addedAt: DateTime.fromMillisecondsSinceEpoch(m['added_at']),
        uploader: m['uploader'] as String?,
        lastPlayedAt: (m['last_played_at'] as num?)?.toInt(),
        chapters: m['chapters'] as String?,
      );

  Video copyWith({
    int? id, String? title, String? filePath, String? thumbnailPath,
    String? sourceUrl, String? platform, int? duration, int? fileSize,
    int? albumId, bool clearAlbum = false, bool? letterboxLandscape,
    int? lastPositionMs, String? uploader, int? lastPlayedAt, String? chapters,
  }) => Video(
        id: id ?? this.id,
        title: title ?? this.title,
        filePath: filePath ?? this.filePath,
        thumbnailPath: thumbnailPath ?? this.thumbnailPath,
        sourceUrl: sourceUrl ?? this.sourceUrl,
        platform: platform ?? this.platform,
        duration: duration ?? this.duration,
        fileSize: fileSize ?? this.fileSize,
        albumId: clearAlbum ? null : (albumId ?? this.albumId),
        letterboxLandscape: letterboxLandscape ?? this.letterboxLandscape,
        lastPositionMs: lastPositionMs ?? this.lastPositionMs,
        addedAt: addedAt,
        uploader: uploader ?? this.uploader,
        lastPlayedAt: lastPlayedAt ?? this.lastPlayedAt,
        chapters: chapters ?? this.chapters,
      );

  String get durationFormatted {
    if (duration <= 0) return '';
    final m = duration ~/ 60;
    final s = duration % 60;
    if (m >= 60) {
      return '${m ~/ 60}:${(m % 60).toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  String get fileSizeFormatted {
    if (fileSize == 0) return '';
    if (fileSize < 1024 * 1024) return '${(fileSize / 1024).toStringAsFixed(1)} KB';
    return '${(fileSize / 1024 / 1024).toStringAsFixed(1)} MB';
  }
}

/// Участок видео, который плеер проматывает сам (реклама, заставка, пауза).
/// Привязан к видео, а не к диапазону повтора: работает и без диапазона, а
/// когда диапазон есть — пропуск внутри него просто срабатывает при каждом
/// проходе.
class SkipSegment {
  final int? id;
  final int videoId;
  final int startMs;
  final int endMs;

  SkipSegment({this.id, required this.videoId, required this.startMs, required this.endMs});

  Duration get start => Duration(milliseconds: startMs);
  Duration get end => Duration(milliseconds: endMs);
  Duration get length => Duration(milliseconds: endMs - startMs);

  Map<String, dynamic> toMap() => {
        'id': id,
        'video_id': videoId,
        'start_ms': startMs,
        'end_ms': endMs,
      };

  factory SkipSegment.fromMap(Map<String, dynamic> m) => SkipSegment(
        id: m['id'],
        videoId: m['video_id'],
        startMs: m['start_ms'],
        endMs: m['end_ms'],
      );
}

class RepeatRange {
  final int? id;
  final int videoId;
  final String label;
  final int startMs;
  final int endMs;
  final bool isDefault;
  final String endBehavior; // 'loop' | 'next'

  RepeatRange({
    this.id,
    required this.videoId,
    required this.label,
    required this.startMs,
    required this.endMs,
    this.isDefault = false,
    this.endBehavior = 'loop',
  });

  Duration get start => Duration(milliseconds: startMs);
  Duration get end => Duration(milliseconds: endMs);

  String get rangeLabel {
    String fmt(Duration d) {
      final m = d.inMinutes;
      final s = d.inSeconds % 60;
      return '$m:${s.toString().padLeft(2, '0')}';
    }
    return '${fmt(start)} — ${fmt(end)}';
  }

  Map<String, dynamic> toMap() => {
        'id': id,
        'video_id': videoId,
        'label': label,
        'start_ms': startMs,
        'end_ms': endMs,
        'is_default': isDefault ? 1 : 0,
        'end_behavior': endBehavior,
      };

  factory RepeatRange.fromMap(Map<String, dynamic> m) => RepeatRange(
        id: m['id'],
        videoId: m['video_id'],
        label: m['label'],
        startMs: m['start_ms'],
        endMs: m['end_ms'],
        isDefault: (m['is_default'] ?? 0) == 1,
        endBehavior: m['end_behavior'] ?? 'loop',
      );

  RepeatRange copyWith({
    int? id, int? videoId, String? label, int? startMs, int? endMs,
    bool? isDefault, String? endBehavior,
  }) => RepeatRange(
        id: id ?? this.id,
        videoId: videoId ?? this.videoId,
        label: label ?? this.label,
        startMs: startMs ?? this.startMs,
        endMs: endMs ?? this.endMs,
        isDefault: isDefault ?? this.isDefault,
        endBehavior: endBehavior ?? this.endBehavior,
      );
}

// ─── Search normalization ─────────────────────────────────────────────────────
//
// Убирает всё что не буква/цифра (пробелы, запятые, дефисы и т.п.) и приводит
// к нижнему регистру. Так "бла бла бла" и "бла, бла, бла" совпадают при поиске.
String normalizeForSearch(String s) {
  return s
      .toLowerCase()
      .replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');
}

// ─── Database ─────────────────────────────────────────────────────────────────

class AppDatabase {
  static final AppDatabase _instance = AppDatabase._internal();
  factory AppDatabase() => _instance;
  AppDatabase._internal();

  Database? _db;

  Future<Database> get db async {
    _db ??= await _initDb();
    return _db!;
  }

  // ── Транзакция «всё или ничего» ───────────────────────────────────────
  // Внутри runInTransaction методы, которые берут исполнитель через _exec, работают
  // в одной транзакции (через значение зоны — их не нужно переписывать под параметр).
  // Любой метод, не переведённый на _exec, внутри транзакции повис бы на блокировке БД,
  // поэтому в транзакцию вызывать только методы из списка ниже.
  static const Symbol _txnKey = #vvTransaction;

  Future<DatabaseExecutor> get _exec async {
    final t = Zone.current[_txnKey];
    if (t is DatabaseExecutor) return t;
    return db;
  }

  /// Выполняет [body] в одной транзакции: при ошибке откатывается всё. Допустимы только
  /// getAlbums, insertAlbum, getAlbumVideoRows, addVideoToAlbumAt, getRangesForVideo,
  /// createRange, getSkipsForVideo, createSkip, updateVideoLetterbox.
  Future<T> runInTransaction<T>(Future<T> Function() body) async {
    if (Zone.current[_txnKey] != null) return body(); // уже внутри транзакции
    final d = await db;
    return d.transaction<T>((txn) => Zone.current.fork(zoneValues: {_txnKey: txn}).run(body));
  }

  Future<Database> _initDb() async {
    final path = join(await getDatabasesPath(), 'videovault.db');
    return openDatabase(
      path,
      version: 11,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE albums (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            cover_path TEXT,
            created_at INTEGER NOT NULL,
            icon TEXT,
            color INTEGER
          )
        ''');
        await db.execute('''
          CREATE TABLE videos (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL,
            file_path TEXT NOT NULL,
            thumbnail_path TEXT,
            source_url TEXT,
            platform TEXT,
            duration INTEGER DEFAULT 0,
            file_size INTEGER DEFAULT 0,
            album_id INTEGER REFERENCES albums(id) ON DELETE SET NULL,
            letterbox_landscape INTEGER DEFAULT 0,
            last_position_ms INTEGER DEFAULT 0,
            added_at INTEGER NOT NULL,
            uploader TEXT,
            last_played_at INTEGER,
            chapters TEXT
          )
        ''');
        await db.execute('''
          CREATE TABLE video_skips (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            video_id INTEGER NOT NULL,
            start_ms INTEGER NOT NULL,
            end_ms INTEGER NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE album_videos (
            album_id INTEGER NOT NULL,
            video_id INTEGER NOT NULL,
            added_at INTEGER NOT NULL,
            position INTEGER,
            PRIMARY KEY (album_id, video_id)
          )
        ''');
        await db.execute('''
          CREATE TABLE repeat_ranges (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            video_id INTEGER NOT NULL REFERENCES videos(id) ON DELETE CASCADE,
            label TEXT NOT NULL,
            start_ms INTEGER NOT NULL,
            end_ms INTEGER NOT NULL,
            is_default INTEGER DEFAULT 0,
            end_behavior TEXT DEFAULT 'loop'
          )
        ''');
        await _createIndexes(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS repeat_ranges (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              video_id INTEGER NOT NULL REFERENCES videos(id) ON DELETE CASCADE,
              label TEXT NOT NULL,
              start_ms INTEGER NOT NULL,
              end_ms INTEGER NOT NULL,
              is_default INTEGER DEFAULT 0,
              end_behavior TEXT DEFAULT 'loop'
            )
          ''');
        }
        if (oldVersion < 3) {
          await db.execute(
              'ALTER TABLE videos ADD COLUMN letterbox_landscape INTEGER DEFAULT 0');
        }
        if (oldVersion < 4) {
          await db.execute(
              'ALTER TABLE videos ADD COLUMN last_position_ms INTEGER DEFAULT 0');
        }
        if (oldVersion < 5) {
          // Видео может состоять в нескольких альбомах сразу — связь
          // "многие ко многим" вместо одной колонки videos.album_id.
          await db.execute('''
            CREATE TABLE IF NOT EXISTS album_videos (
              album_id INTEGER NOT NULL,
              video_id INTEGER NOT NULL,
              added_at INTEGER NOT NULL,
              PRIMARY KEY (album_id, video_id)
            )
          ''');
          // Переносим существующие привязки (album_id -> связь).
          await db.execute('''
            INSERT OR IGNORE INTO album_videos (album_id, video_id, added_at)
            SELECT album_id, id, added_at FROM videos WHERE album_id IS NOT NULL
          ''');
        }
        if (oldVersion < 6) {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS video_skips (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              video_id INTEGER NOT NULL,
              start_ms INTEGER NOT NULL,
              end_ms INTEGER NOT NULL
            )
          ''');
        }
        if (oldVersion < 7) {
          // Свой порядок видео в альбоме (перетаскивание). NULL = порядок не
          // задавали: такие видео идут сверху от новых к старым, как и раньше.
          await db.execute('ALTER TABLE album_videos ADD COLUMN position INTEGER');
        }
        if (oldVersion < 8) {
          // Значок и цвет альбома (правка альбома).
          await db.execute('ALTER TABLE albums ADD COLUMN icon TEXT');
          await db.execute('ALTER TABLE albums ADD COLUMN color INTEGER');
        }
        if (oldVersion < 9) {
          // Автор/канал (сортировка по исполнителю) и время последнего просмотра
          // (раздел «Продолжить просмотр»).
          await db.execute('ALTER TABLE videos ADD COLUMN uploader TEXT');
          await db.execute('ALTER TABLE videos ADD COLUMN last_played_at INTEGER');
        }
        if (oldVersion < 10) {
          // Главы видео (JSON из yt-dlp), см. VideoChapter.
          await db.execute('ALTER TABLE videos ADD COLUMN chapters TEXT');
        }
        if (oldVersion < 11) {
          // Внешние ключи в SQLite здесь не включены, поэтому осиротевшие строки (оставшиеся
          // от старых версий удаления) чистим один раз вручную и добавляем индексы.
          await db.execute('DELETE FROM video_skips WHERE video_id NOT IN (SELECT id FROM videos)');
          await db.execute('DELETE FROM repeat_ranges WHERE video_id NOT IN (SELECT id FROM videos)');
          await db.execute('DELETE FROM album_videos WHERE video_id NOT IN (SELECT id FROM videos) '
              'OR album_id NOT IN (SELECT id FROM albums)');
          await db.execute('UPDATE videos SET album_id = NULL '
              'WHERE album_id IS NOT NULL AND album_id NOT IN (SELECT id FROM albums)');
          await _createIndexes(db);
        }
      },
    );
  }

  /// Индексы по video_id/album_id: без них каждый запрос «диапазоны/пропуски/альбомы этого
  /// видео» перебирает всю таблицу (а таких запросов на экран библиотеки сотни).
  static Future<void> _createIndexes(Database db) async {
    await db.execute('CREATE INDEX IF NOT EXISTS idx_album_videos_video ON album_videos(video_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_repeat_ranges_video ON repeat_ranges(video_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_video_skips_video ON video_skips(video_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_videos_album ON videos(album_id)');
  }

  // ── Albums ─────────────────────────────────────────────────────────────

  Future<List<Album>> getAlbums() async {
    final d = await _exec;
    final rows = await d.query('albums', orderBy: 'created_at DESC');
    return rows.map(Album.fromMap).toList();
  }

  Future<int> insertAlbum(Album album) async {
    final d = await _exec;
    final id = await d.insert('albums', album.toMap());
    DBChangeNotifier.instance.bump();
    return id;
  }

  Future<void> updateAlbum(Album album) async {
    final d = await db;
    await d.update('albums', album.toMap(), where: 'id = ?', whereArgs: [album.id]);
    DBChangeNotifier.instance.bump();
  }

  Future<void> deleteAlbum(int id) async {
    final d = await db;
    await d.transaction((txn) async {
      await txn.delete('album_videos', where: 'album_id = ?', whereArgs: [id]);
      // Внешние ключи не включены, поэтому «ON DELETE SET NULL» сам не сработает.
      await txn.update('videos', {'album_id': null}, where: 'album_id = ?', whereArgs: [id]);
      await txn.delete('albums', where: 'id = ?', whereArgs: [id]);
    });
    DBChangeNotifier.instance.bump();
  }

  // ── Videos ─────────────────────────────────────────────────────────────

  Future<List<Video>> getAllVideos() async {
    final d = await db;
    final rows = await d.query('videos', orderBy: 'added_at DESC');
    return rows.map(Video.fromMap).where((v) => !kHiddenVideoIds.contains(v.id)).toList();
  }

  Future<List<Video>> getVideosByAlbum(int albumId) async {
    final d = await db;
    final rows = await d.rawQuery('''
      SELECT v.* FROM videos v
      JOIN album_videos av ON av.video_id = v.id
      WHERE av.album_id = ?
      ORDER BY (av.position IS NULL) DESC, av.position ASC, v.added_at DESC
    ''', [albumId]);
    return rows.map(Video.fromMap).where((v) => !kHiddenVideoIds.contains(v.id)).toList();
  }

  /// Ставит одному видео позицию в альбоме (например, номер в плейлисте).
  Future<void> setAlbumVideoPosition(int albumId, int videoId, int position) async {
    final d = await db;
    await d.update('album_videos', {'position': position},
        where: 'album_id = ? AND video_id = ?', whereArgs: [albumId, videoId]);
    DBChangeNotifier.instance.bump();
  }

  /// Сохраняет порядок видео в альбоме: позиция = индекс в [orderedVideoIds].
  /// Новые видео (без позиции) потом встают сверху, остальные — в этом порядке.
  Future<void> setAlbumOrder(int albumId, List<int> orderedVideoIds) async {
    final d = await db;
    final batch = d.batch();
    for (var i = 0; i < orderedVideoIds.length; i++) {
      batch.update('album_videos', {'position': i},
          where: 'album_id = ? AND video_id = ?',
          whereArgs: [albumId, orderedVideoIds[i]]);
    }
    await batch.commit(noResult: true);
    DBChangeNotifier.instance.bump();
  }

  /// Поиск игнорирует регистр и любые символы-разделители (запятые, дефисы,
  /// пробелы и т.п.) — "бла бла бла" находит "бла, бла, бла".
  Future<List<Video>> searchVideos(String query) async {
    final all = await getAllVideos();
    final normQuery = normalizeForSearch(query);
    if (normQuery.isEmpty) return all;
    return all.where((v) => normalizeForSearch(v.title).contains(normQuery)).toList();
  }

  Future<int> insertVideo(Video video) async {
    final d = await db;
    final id = await d.insert('videos', video.toMap());
    // Вызывающий код передаёт один albumId (скачивание/импорт) — кладём
    // его в связь; дальше видео можно добавлять в другие альбомы.
    if (video.albumId != null) {
      await d.insert('album_videos', {
        'album_id': video.albumId,
        'video_id': id,
        'added_at': DateTime.now().millisecondsSinceEpoch,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    DBChangeNotifier.instance.bump();
    return id;
  }

  Future<void> updateVideo(Video video) async {
    final d = await db;
    await d.update('videos', video.toMap(), where: 'id = ?', whereArgs: [video.id]);
    DBChangeNotifier.instance.bump();
  }

  /// Массово ДОБАВИТЬ видео в альбом (мультивыбор). Видео не "переезжает" —
  /// остаётся и в других альбомах, где уже состоит. albumId == null убирает
  /// эти видео из всех альбомов.
  Future<void> setAlbumForVideos(List<int> videoIds, int? albumId) async {
    final d = await db;
    final batch = d.batch();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final id in videoIds) {
      if (albumId == null) {
        batch.delete('album_videos', where: 'video_id = ?', whereArgs: [id]);
      } else {
        batch.insert('album_videos',
            {'album_id': albumId, 'video_id': id, 'added_at': now},
            conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    }
    await batch.commit(noResult: true);
    DBChangeNotifier.instance.bump();
  }

  /// Убирает видео из ОДНОГО альбома (из общей библиотеки не удаляет).
  Future<void> removeVideosFromAlbum(List<int> videoIds, int albumId) async {
    final d = await db;
    final batch = d.batch();
    for (final id in videoIds) {
      batch.delete('album_videos',
          where: 'album_id = ? AND video_id = ?', whereArgs: [albumId, id]);
    }
    await batch.commit(noResult: true);
    DBChangeNotifier.instance.bump();
  }

  /// Уже скачанное/сохранённое видео с той же исходной ссылкой (сравнение по
  /// нормализованной ссылке, чтобы youtu.be/…?si=… и watch?v=… считались одним
  /// и тем же видео). null — такого ещё нет.
  Future<Video?> findVideoBySourceUrl(String url) async {
    final key = normalizeVideoUrl(url);
    final d = await db;
    final rows = await d.query('videos', where: 'source_url IS NOT NULL');
    for (final r in rows) {
      final src = r['source_url'] as String?;
      if (src != null && normalizeVideoUrl(src) == key) return Video.fromMap(r);
    }
    return null;
  }

  /// id альбомов, в которых сейчас состоит видео.
  Future<Set<int>> getAlbumIdsForVideo(int videoId) async {
    final d = await db;
    final rows = await d.query('album_videos',
        columns: ['album_id'], where: 'video_id = ?', whereArgs: [videoId]);
    return rows.map((r) => r['album_id'] as int).toSet();
  }

  /// Все связи «альбом — видео» с позициями (для резервной копии).
  Future<List<Map<String, dynamic>>> getAlbumVideoRows() async {
    final d = await _exec;
    return d.query('album_videos', columns: ['album_id', 'video_id', 'position']);
  }

  /// Добавляет видео в альбом (если ещё не там) и, если задана, ставит позицию.
  Future<void> addVideoToAlbumAt(int albumId, int videoId, int? position) async {
    final d = await _exec;
    await d.insert(
        'album_videos',
        {'album_id': albumId, 'video_id': videoId, 'added_at': DateTime.now().millisecondsSinceEpoch},
        conflictAlgorithm: ConflictAlgorithm.ignore);
    if (position != null) {
      await d.update('album_videos', {'position': position},
          where: 'album_id = ? AND video_id = ?', whereArgs: [albumId, videoId]);
    }
    DBChangeNotifier.instance.bump();
  }

  /// Приводит набор альбомов видео к [albumIds]: лишние связи удаляет,
  /// недостающие добавляет.
  Future<void> setVideoAlbums(int videoId, Set<int> albumIds) async {
    final d = await db;
    final current = await getAlbumIdsForVideo(videoId);
    final batch = d.batch();
    for (final a in current.difference(albumIds)) {
      batch.delete('album_videos',
          where: 'album_id = ? AND video_id = ?', whereArgs: [a, videoId]);
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final a in albumIds.difference(current)) {
      batch.insert('album_videos',
          {'album_id': a, 'video_id': videoId, 'added_at': now},
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
    DBChangeNotifier.instance.bump();
  }

  Future<void> deleteVideo(int id) async {
    final d = await db;
    // Одной транзакцией: сбой посередине не оставит «осиротевших» диапазонов и пропусков.
    await d.transaction((txn) async {
      await txn.delete('album_videos', where: 'video_id = ?', whereArgs: [id]);
      await txn.delete('video_skips', where: 'video_id = ?', whereArgs: [id]);
      await txn.delete('repeat_ranges', where: 'video_id = ?', whereArgs: [id]);
      await txn.delete('videos', where: 'id = ?', whereArgs: [id]);
    });
    DBChangeNotifier.instance.bump();
  }

  Future<Video?> getVideoById(int id) async {
    final d = await db;
    final rows = await d.query('videos', where: 'id = ?', whereArgs: [id]);
    return rows.isNotEmpty ? Video.fromMap(rows.first) : null;
  }

  Future<void> updateVideoTitle(int id, String title) async {
    final d = await db;
    await d.update('videos', {'title': title}, where: 'id = ?', whereArgs: [id]);
    DBChangeNotifier.instance.bump();
  }

  /// [thumbnailPath] == null убирает кастомную обложку (вернётся плейсхолдер).
  Future<void> updateVideoThumbnail(int id, String? thumbnailPath) async {
    final d = await db;
    await d.update('videos', {'thumbnail_path': thumbnailPath},
        where: 'id = ?', whereArgs: [id]);
    DBChangeNotifier.instance.bump();
  }

  /// Настройка просмотра для ВЕРТИКАЛЬНОГО видео: показывать ли его в
  /// горизонтальной рамке (16:9) с полосами по бокам вместо родной
  /// вертикальной формы. Для видео, которые и так горизонтальные, эта
  /// настройка ни на что не влияет — они уже показываются в своём
  /// естественном формате.
  Future<void> updateVideoLetterbox(int id, bool letterboxLandscape) async {
    final d = await _exec;
    await d.update('videos', {'letterbox_landscape': letterboxLandscape ? 1 : 0},
        where: 'id = ?', whereArgs: [id]);
    DBChangeNotifier.instance.bump();
  }

  /// Сохраняет позицию просмотра для "продолжить с места остановки".
  /// Без DBChangeNotifier.bump() специально — вызывается часто (раз в
  /// несколько секунд во время просмотра), а bump() заставил бы списки
  /// видео на Home/Albums перезагружаться в реальном времени без надобности.
  Future<void> updateLastPosition(int id, int positionMs) async {
    final d = await db;
    // last_played_at обновляем, только когда есть что «продолжать» (позиция > 0):
    // сброс в 0 по окончании просмотра убирает видео из «Продолжить просмотр».
    await d.update(
        'videos',
        {
          'last_position_ms': positionMs,
          if (positionMs > 0) 'last_played_at': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'id = ?', whereArgs: [id]);
  }

  // ── Repeat ranges ─────────────────────────────────────────────────────

  Future<List<RepeatRange>> getRangesForVideo(int videoId) async {
    final d = await _exec;
    final rows = await d.query('repeat_ranges',
        where: 'video_id = ?', whereArgs: [videoId], orderBy: 'id ASC');
    return rows.map(RepeatRange.fromMap).toList();
  }

  // ── Пропуски (реклама и т.п.) ──────────────────────────────────────────
  // Без DBChangeNotifier.bump(): списки видео от пропусков не меняются.

  Future<List<SkipSegment>> getSkipsForVideo(int videoId) async {
    final d = await _exec;
    final rows = await d.query('video_skips',
        where: 'video_id = ?', whereArgs: [videoId], orderBy: 'start_ms ASC');
    return rows.map(SkipSegment.fromMap).toList();
  }

  Future<int> createSkip(SkipSegment skip) async {
    final d = await _exec;
    final map = skip.toMap()..remove('id');
    return d.insert('video_skips', map);
  }

  Future<void> deleteSkip(int id) async {
    final d = await db;
    await d.delete('video_skips', where: 'id = ?', whereArgs: [id]);
  }

  Future<RepeatRange?> getDefaultRange(int videoId) async {
    final d = await db;
    final rows = await d.query('repeat_ranges',
        where: 'video_id = ? AND is_default = 1', whereArgs: [videoId], limit: 1);
    return rows.isNotEmpty ? RepeatRange.fromMap(rows.first) : null;
  }

  Future<int> createRange(RepeatRange range) async {
    late int id;
    Future<void> body(DatabaseExecutor txn) async {
      if (range.isDefault) {
        await txn.update('repeat_ranges', {'is_default': 0},
            where: 'video_id = ?', whereArgs: [range.videoId]);
      }
      final map = range.toMap()..remove('id');
      id = await txn.insert('repeat_ranges', map);
    }

    final outer = Zone.current[_txnKey];
    if (outer is DatabaseExecutor) {
      await body(outer); // уже в транзакции восстановления — вложенную не открываем
    } else {
      final d = await db;
      await d.transaction((txn) => body(txn));
    }
    DBChangeNotifier.instance.bump();
    return id;
  }

  /// Делает диапазон [rangeId] единственным дефолтным для видео [videoId].
  /// Если [rangeId] == null — снимает флаг "по умолчанию" со всех диапазонов видео.
  Future<void> setDefaultRange(int videoId, int? rangeId) async {
    final d = await db;
    await d.transaction((txn) async {
      await txn.update('repeat_ranges', {'is_default': 0},
          where: 'video_id = ?', whereArgs: [videoId]);
      if (rangeId != null) {
        await txn.update('repeat_ranges', {'is_default': 1},
            where: 'id = ?', whereArgs: [rangeId]);
      }
    });
    DBChangeNotifier.instance.bump();
  }

  Future<void> deleteRange(int id) async {
    final d = await db;
    await d.delete('repeat_ranges', where: 'id = ?', whereArgs: [id]);
    DBChangeNotifier.instance.bump();
  }
}
