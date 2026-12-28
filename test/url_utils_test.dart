import 'package:flutter_test/flutter_test.dart';
import 'package:videovault/services/url_utils.dart';

// Чистая логика ссылок: от неё зависят защита от подстановки опций yt-dlp, поиск дубликатов
// при скачивании и восстановление из резервной копии.
void main() {
  group('isSafeWebUrl', () {
    test('обычные http(s)-ссылки проходят', () {
      expect(isSafeWebUrl('https://www.youtube.com/watch?v=dQw4w9WgXcQ'), isTrue);
      expect(isSafeWebUrl('http://example.com/a'), isTrue);
      expect(isSafeWebUrl('https://youtu.be/dQw4w9WgXcQ?si=x'), isTrue);
    });

    test('опции командной строки, чужие схемы и мусор отклоняются', () {
      for (final bad in [
        '--exec=touch /sdcard/x',
        '-o /sdcard/x https://a.b',
        'file:///data/data/com.example.videovault/databases/videovault.db',
        'content://media/external/video/1',
        'javascript:alert(1)',
        'ftp://example.com/video.mp4',
        'http://',
        '',
        ' https://example.com',
        'https://exa mple.com/',
        'https://example.com/\nsecond-line',
      ]) {
        expect(isSafeWebUrl(bad), isFalse, reason: bad);
      }
    });

    test('слишком длинная ссылка отклоняется', () {
      expect(isSafeWebUrl('https://example.com/${'a' * 5000}'), isFalse);
    });
  });

  group('canonicalYoutubeVideoUrl', () {
    const id = 'dQw4w9WgXcQ';
    const want = 'https://www.youtube.com/watch?v=$id';

    test('разные формы ссылки на одно видео дают одну чистую ссылку', () {
      for (final u in [
        'https://www.youtube.com/watch?v=$id',
        'https://m.youtube.com/watch?v=$id',
        'https://m.youtube.com/watch?v=$id&list=PLabc&index=3&t=42s&pp=abc',
        'https://youtube.com/watch?feature=share&v=$id',
        'https://music.youtube.com/watch?v=$id&si=xyz',
        'https://youtu.be/$id',
        'https://youtu.be/$id?si=trk&t=10',
        'https://www.youtube.com/shorts/$id',
        'https://m.youtube.com/shorts/$id?feature=share',
        'https://www.youtube.com/live/$id?feature=share',
        'https://www.youtube.com/embed/$id',
        '  https://m.youtube.com/watch?v=$id  ',
      ]) {
        expect(canonicalYoutubeVideoUrl(u), want, reason: u);
      }
    });

    test('страницы, не являющиеся видео, и чужие сайты дают null', () {
      for (final u in [
        'https://m.youtube.com/',
        'https://m.youtube.com/feed/subscriptions',
        'https://m.youtube.com/results?search_query=cats',
        'https://www.youtube.com/playlist?list=PLabc',
        'https://www.youtube.com/@channel',
        'https://www.youtube.com/watch',
        'https://www.youtube.com/watch?v=short',
        'https://www.youtube.com/watch?v=${id}XX',
        'https://evil.com/watch?v=$id',
        'https://notyoutube.com/watch?v=$id',
        'https://youtube.com.evil.com/watch?v=$id',
        'vnd.youtube://watch?v=$id',
        '--exec=x',
        '',
      ]) {
        expect(canonicalYoutubeVideoUrl(u), isNull, reason: u);
      }
    });
  });

  group('normalizeVideoUrl', () {
    test('все формы одной ссылки YouTube совпадают', () {
      const id = 'dQw4w9WgXcQ';
      final keys = {
        normalizeVideoUrl('https://www.youtube.com/watch?v=$id'),
        normalizeVideoUrl('https://m.youtube.com/watch?v=$id&t=5s'),
        normalizeVideoUrl('https://youtu.be/$id?si=abc'),
        normalizeVideoUrl('https://www.youtube.com/shorts/$id'),
        normalizeVideoUrl('https://music.youtube.com/watch?v=$id'),
      };
      expect(keys.length, 1);
    });

    test('идентификатор YouTube регистрозависим', () {
      expect(normalizeVideoUrl('https://youtu.be/AbCdEfGhIjK'),
          isNot(normalizeVideoUrl('https://youtu.be/abcdefghijk')));
    });

    test('трекинговые параметры и слэш в конце не мешают', () {
      expect(normalizeVideoUrl('https://www.instagram.com/reel/AbCdEf/?igsh=xyz&utm_source=a'),
          normalizeVideoUrl('https://www.instagram.com/reel/AbCdEf'));
    });

    test('регистр идентификатора у Instagram/TikTok различает РАЗНЫЕ ролики', () {
      expect(normalizeVideoUrl('https://www.instagram.com/reel/AbCdEf/'),
          isNot(normalizeVideoUrl('https://www.instagram.com/reel/abcdef/')));
    });

    test('регистр хоста не важен', () {
      expect(normalizeVideoUrl('https://WWW.Instagram.COM/reel/AbCdEf/'),
          normalizeVideoUrl('https://www.instagram.com/reel/AbCdEf/'));
    });

    test('не ссылка возвращается как есть (в нижнем регистре)', () {
      expect(normalizeVideoUrl('  Просто Текст '), 'просто текст');
    });
  });
}
