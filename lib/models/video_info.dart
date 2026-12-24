import '../models/database.dart' show VideoChapter;
import '../i18n/i18n.dart';

class VideoInfo {
  final String title;
  final int duration;
  final String? thumbnail;
  final String platform;
  final String uploader;
  final List<String> qualities;
  /// Оценка размера файла по качеству в байтах (ключ — высота без «p»).
  /// Есть не для всех качеств, у старого сервера пусто.
  final Map<String, int> qualitySizes;
  /// Главы видео (если автор их разметил).
  final List<VideoChapter> chapters;

  VideoInfo({
    required this.title,
    required this.duration,
    this.thumbnail,
    required this.platform,
    required this.uploader,
    required this.qualities,
    this.qualitySizes = const {},
    this.chapters = const [],
  });

  String? get chaptersJson => VideoChapter.encodeList(chapters);

  static Map<String, int> _parseSizes(dynamic raw) {
    final out = <String, int>{};
    if (raw is Map) {
      raw.forEach((k, v) {
        if (v is num) out[k.toString().replaceAll('p', '')] = v.toInt();
      });
    }
    return out;
  }

  /// «1080p» для числового качества, иначе (сервер не смог определить
  /// высоты — значение «best») — «Лучшее доступное».
  String qualityLabel(String q) {
    if (q == 'audio_m4a') return tr('Только аудио (m4a)');
    if (q == 'audio_mp3') return tr('Только аудио (MP3)');
    return RegExp(r'^\d+$').hasMatch(q) ? '${q}p' : tr('Лучшее доступное');
  }

  /// «~85 МБ» / «~1.2 ГБ», либо null, если оценки нет.
  String? qualitySizeLabel(String q) {
    final bytes = qualitySizes[q];
    if (bytes == null || bytes <= 0) return null;
    final mb = bytes / 1024 / 1024;
    return mb >= 1024 ? trf('~{0} ГБ', [(mb / 1024).toStringAsFixed(1)]) : trf('~{0} МБ', [mb.round()]);
  }

  /// «1080p · ~85 МБ» (или просто «1080p», если размер неизвестен).
  String qualityFullLabel(String q) {
    final size = qualitySizeLabel(q);
    return size == null ? qualityLabel(q) : '${qualityLabel(q)} · $size';
  }

  factory VideoInfo.fromJson(Map<String, dynamic> j) => VideoInfo(
        title:     j['title']    ?? 'Unknown',
        duration:  j['duration'] ?? 0,
        thumbnail: j['thumbnail'],
        platform:  j['platform'] ?? 'other',
        uploader:  j['uploader'] ?? '',
        // Убираем лишнюю 'p' если сервер вдруг её пришлёт
        qualities: List<String>.from(j['qualities'] ?? ['best'])
            .map((q) => q.replaceAll('p', ''))
            .toList(),
        qualitySizes: _parseSizes(j['quality_sizes']),
      );

  String get durationFormatted {
    final m = duration ~/ 60, s = duration % 60;
    if (m >= 60) return '${m ~/ 60}:${(m % 60).toString().padLeft(2,'0')}:${s.toString().padLeft(2,'0')}';
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}
