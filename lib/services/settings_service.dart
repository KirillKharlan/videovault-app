import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum PlaybackMode { video, music }

/// Глобальные настройки приложения — читается/меняется через одну вкладку
/// "Настройки" в нижнем меню, хранится в SharedPreferences (просто
/// ключ-значение, без отдельной таблицы в БД — это настройки приложения в
/// целом, а не данные про конкретное видео).
class SettingsService extends ChangeNotifier {
  SettingsService._();
  static final instance = SettingsService._();

  static const _keyPlaybackMode = 'playback_mode';
  static const _keyDefaultQuality = 'default_quality';
  static const _keySponsorBlock = 'sponsorblock';
  static const _keyHomeSort = 'home_sort';
  static const _keyBgLeavesApp = 'bg_audio_leaves_app';
  static const _keyAlbumModes = 'album_modes';

  /// Свой режим воспроизведения у альбома (по id); нет записи — общий [mode].
  final Map<int, PlaybackMode> albumModes = {};

  /// Музыкальный режим для видео, открытого из альбома [albumId] (null — из общей библиотеки).
  bool isMusicFor(int? albumId) => (albumModes[albumId] ?? mode) == PlaybackMode.music;

  PlaybackMode mode = PlaybackMode.video;
  bool _loaded = false;

  /// Качество по умолчанию: null — спрашивать при каждой загрузке, 'best' — лучшее
  /// доступное, иначе высота в пикселях ('1080'). Если такого качества у видео нет,
  /// показывается обычный выбор с пояснением.
  String? defaultQuality;

  /// Автопропуск рекламных вставок (SponsorBlock) для видео с YouTube.
  bool sponsorBlock = true;

  /// «Свернуть, звук в фоне» в плеере: true — приложение сразу уходит на рабочий
  /// стол; false (по умолчанию) — закрывается только плеер, пользователь остаётся
  /// в приложении, а звук продолжает играть.
  bool backgroundLeavesApp = false;

  /// Сортировка списка видео на главном экране (имя значения HomeSort в home_screen.dart).
  String homeSort = 'newest';

  /// В режиме музыки позиция просмотра не запоминается и не предлагается —
  /// используется playback_manager.dart, чтобы полностью пропускать логику
  /// "продолжить с места остановки" (диапазоны повтора при этом не
  /// затрагиваются, это отдельная фича).
  bool get isMusicMode => mode == PlaybackMode.music;

  Future<void> load() async {
    if (_loaded) return;
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_keyPlaybackMode);
    mode = saved == 'music' ? PlaybackMode.music : PlaybackMode.video;
    defaultQuality = prefs.getString(_keyDefaultQuality);
    sponsorBlock = prefs.getBool(_keySponsorBlock) ?? true;
    homeSort = prefs.getString(_keyHomeSort) ?? 'newest';
    backgroundLeavesApp = prefs.getBool(_keyBgLeavesApp) ?? false;
    try {
      final raw = jsonDecode(prefs.getString(_keyAlbumModes) ?? '{}') as Map<String, dynamic>;
      for (final e in raw.entries) {
        final id = int.tryParse(e.key);
        if (id != null) albumModes[id] = e.value == 'music' ? PlaybackMode.music : PlaybackMode.video;
      }
    } catch (_) {
      // Повреждённое значение — все альбомы следуют общей настройке.
    }
    _loaded = true;
    notifyListeners();
  }

  /// [newMode] == null — альбомы снова следуют общей настройке.
  Future<void> setAlbumModes(List<int> ids, PlaybackMode? newMode) async {
    for (final id in ids) {
      if (newMode == null) {
        albumModes.remove(id);
      } else {
        albumModes[id] = newMode;
      }
    }
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyAlbumModes, jsonEncode({
      for (final e in albumModes.entries) '${e.key}': e.value == PlaybackMode.music ? 'music' : 'video',
    }));
  }

  Future<void> setDefaultQuality(String? quality) async {
    defaultQuality = quality;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    if (quality == null) {
      await prefs.remove(_keyDefaultQuality);
    } else {
      await prefs.setString(_keyDefaultQuality, quality);
    }
  }

  Future<void> setHomeSort(String sort) async {
    homeSort = sort;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyHomeSort, sort);
  }

  Future<void> setBackgroundLeavesApp(bool value) async {
    backgroundLeavesApp = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keyBgLeavesApp, value);
  }

  Future<void> setSponsorBlock(bool enabled) async {
    sponsorBlock = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keySponsorBlock, enabled);
  }

  Future<void> setMode(PlaybackMode newMode) async {
    if (mode == newMode) return;
    mode = newMode;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyPlaybackMode, newMode == PlaybackMode.music ? 'music' : 'video');
  }
}
