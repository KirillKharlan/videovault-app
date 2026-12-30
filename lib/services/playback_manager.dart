import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:audio_session/audio_session.dart';
import 'package:just_audio/just_audio.dart';
import 'package:video_player/video_player.dart';
import 'package:chewie/chewie.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../models/database.dart';
import '../widgets/volume_dialog.dart';
import 'pip_service.dart';
import 'settings_service.dart';
import '../i18n/i18n.dart';

/// Центральное хранилище состояния воспроизведения — живёт ВНЕ PlayerScreen,
/// поэтому видео продолжает играть при сворачивании плеера (мини-окно внутри
/// приложения, системный PiP, или полностью в фоне со звуком).
///
/// ВАЖНО: колбэки для кнопок (PiP Actions, уведомление фонового
/// воспроизведения) регистрируются здесь ОДИН РАЗ на весь жизненный цикл
/// приложения — не в PlayerScreen. Иначе после сворачивания и закрытия
/// экрана плеера (dispose PlayerScreen) кнопки в уведомлении/PiP переставали
/// бы работать, хотя видео продолжает играть.
/// Когда у видео сохранены И диапазон повтора, И позиция остановки —
/// PlaybackManager сам не решает, что применить, а выставляет это поле,
/// чтобы PlayerScreen спросил пользователя. По умолчанию (пока не спросили)
/// уже применён диапазон — он безопаснее как дефолт, но пользователь может
/// переключиться на позицию.
class ResumeChoice {
  final Duration position;
  final RepeatRange range;
  ResumeChoice(this.position, this.range);
}

class PlaybackManager extends ChangeNotifier {
  PlaybackManager._internal() {
    PipService.instance.onPlayPauseAction = togglePlayPause;
    PipService.instance.onPlayAction = play;
    PipService.instance.onPauseAction = pause;
    PipService.instance.onSeekToAction = (ms) => seekTo(Duration(milliseconds: ms));
    PipService.instance.onSkipNextAction = playNext;
    PipService.instance.onSkipPrevAction = playPrevious;
    PipService.instance.onForward10Action = () => skipForward(const Duration(seconds: 10));
    PipService.instance.onStopAction = () => close();
    PipService.instance.onUserLeaveHint = _onUserLeaveHint;
    // Если вместо фона включилось окно PiP (автозаход в PiP), видео должно
    // остаться видео, а не уйти в звук.
    PipService.instance.addListener(_onPipChanged);
    WidgetsBinding.instance.addObserver(_LifecycleBridge(this));
  }
  static final PlaybackManager instance = PlaybackManager._internal();

  final _db = AppDatabase();

  VideoPlayerController? controller;
  ChewieController? chewieController;
  Video? currentVideo;
  List<Video>? playlist;
  int currentIndex = 0;

  bool isMinimized = false;
  /// Полностью в фоне со звуком (foreground service + уведомление) —
  /// отдельно от isMinimized, поскольку в этом режиме приложение может быть
  /// вообще не открыто (пользователь на рабочем столе/в другом приложении).
  bool isBackgroundAudio = false;
  bool isLoading = false;
  bool hasError = false;

  // ── Диапазон повтора (активный сейчас — из сохранённых или "на лету") ───
  RepeatRange? activeRange;
  bool adhocLoop = false;
  Duration? adhocStart;
  Duration? adhocEnd;
  bool _endHandled = false;

  bool _wakelockOn = false;

  // ── Громкость (общая для видео, аудио-движка и ползунка в полноэкранном режиме) ──
  double volume = 1.0;

  // ── Фоновый звук ─────────────────────────────────────────────────────
  // video_player на Android привязан к поверхности (Surface): когда приложение
  // сворачивается, поверхность уничтожается и плагин останавливает/пересоздаёт
  // плеер — звук обрывается, даже если процесс держит foreground-сервис.
  // Поэтому в режиме «звук в фоне» при сворачивании звук передаётся
  // отдельному аудиоплееру (just_audio — ему поверхность не нужна), а при
  // возврате в приложение — обратно в видео с того же места. Пропуски,
  // диапазон повтора и переход к следующему видео работают в обоих режимах
  // через один и тот же _tick().
  AudioPlayer? _audio;
  // handleAudioSessionActivation: false — just_audio НЕ забирает аудиофокус сам. Раньше
  // его запрос при старте аудиоплеера мгновенно ставил на паузу ExoPlayer видео (тот держит
  // фокус), а сам аудиоплеер ещё только запускался: отсюда слышимый провал при сворачивании.
  // Фокус берём вручную (_setAudioSessionActive) уже ПОСЛЕ того, как звук передан.
  AudioPlayer _ensureAudio() => _audio ??= AudioPlayer(handleAudioSessionActivation: false);
  bool _audioActive = false;
  bool _audioSwitching = false;
  StreamSubscription<Duration>? _audioPosSub;
  StreamSubscription<PlayerState>? _audioStateSub;
  // Аудиоплеер заранее открывает файл текущего видео (пока приложение ещё на экране),
  // иначе при сворачивании звук пропадал бы на время загрузки файла.
  int? _preparedAudioVideoId;
  Future<void>? _preparing;
  Stopwatch? _leaveWatch; // сколько прошло с момента, когда запомнили позицию видео
  bool _playingAtLeave = false;
  Duration _positionAtLeave = Duration.zero;
  int? _videoControllerVideoId;

  // ── Автопереход: значок «играет» в уведомлении ──────────────────────────
  // На время смены ролика плеер на мгновение «не играет» (старый закончился, новый ещё
  // грузится) — без этой защёлки в уведомлении и в PiP мелькал/залипал значок паузы.
  bool _autoAdvancing = false;
  int? _transitionTargetId;
  Timer? _transitionTimer;

  void _beginTransition(Video target) {
    _autoAdvancing = true;
    _transitionTargetId = target.id;
    _transitionTimer?.cancel();
    // Предохранитель: если новый ролик так и не заиграл (ошибка/нет файла) — не врём
    // в уведомлении «играет» дольше нескольких секунд.
    _transitionTimer = Timer(const Duration(seconds: 6), () {
      _autoAdvancing = false;
      _syncPipState();
    });
  }

  // ── Продолжить с места остановки ────────────────────────────────────
  // Порог, ниже/выше которого не считаем нужным ни сохранять, ни
  // предлагать резюме — самое начало или практически конец видео.
  static const _resumeThreshold = Duration(seconds: 5);
  DateTime? _lastPositionSaveTime;
  /// Не null только когда у видео есть И диапазон, И позиция остановки —
  /// PlayerScreen должен спросить пользователя и, если выбрана позиция,
  /// заново перемотать (по умолчанию уже применён диапазон при загрузке).
  ResumeChoice? pendingResumeChoice;

  // ── Пропуски (реклама, заставки) ───────────────────────────────────────
  /// Участки текущего видео, которые проматываются автоматически. Работают
  /// и с диапазоном повтора, и без него.
  List<SkipSegment> skips = [];
  /// Общий выключатель на время сессии: можно временно посмотреть всё как
  /// есть, не удаляя пропуски.
  bool skipsEnabled = true;
  /// Начало пропуска, которое уже отметили, но конец ещё нет (плеер в этот
  /// момент показывает панель "Конец здесь").
  Duration? pendingSkipStart;
  DateTime? _lastSkipAt;

  // ── Таймер сна ───────────────────────────────────────────────────────
  Duration? sleepTimerRemaining;
  Timer? _sleepTimer;
  DateTime? _sleepTimerEndsAt;

  bool get hasNext => playlist != null && currentIndex < playlist!.length - 1;
  bool get hasPrevious => playlist != null && currentIndex > 0;
  bool get isPlaying => _audioActive
      ? ((_audio?.playing ?? false) &&
          _audio?.processingState != ProcessingState.completed)
      : (controller?.value.isPlaying ?? false);

  bool get isLoopActive => activeRange != null || adhocLoop;
  Duration get effectiveStart =>
      activeRange?.start ?? adhocStart ?? Duration.zero;
  Duration get effectiveEnd =>
      activeRange?.end ?? adhocEnd ?? (controller?.value.duration ?? Duration.zero);
  String get endBehavior => activeRange?.endBehavior ?? 'loop';

  /// Альбом, из которого открыли плейлист: от него зависит режим видео/музыка.
  int _sourceAlbumId = 0;
  bool get _isMusic => SettingsService.instance.isMusicFor(_sourceAlbumId);

  /// [startAt]/[autoPlay]/[force] нужны только при возврате из фонового звука
  /// (см. _returnToVideo): создать видео-плеер заново с места, где остановился звук.
  Future<void> loadAndPlay(Video video, {
    List<Video>? playlist,
    int? index,
    Duration? startAt,
    bool autoPlay = true,
    bool force = false,
    // true — вызов из самого менеджера (автопереход/«следующее»): звук ведёт аудиопоток,
    // новый ролик грузим в него. Открытие ролика пользователем из списка — false.
    bool keepAudioEngine = false,
    // Откуда открыли: id альбома, 0 — общая библиотека, null — не менять (автопереход).
    int? albumId,
  }) async {
    if (!force && currentVideo?.id == video.id && controller != null && !hasError) {
      if (albumId != null) _sourceAlbumId = albumId;
      isMinimized = false;
      // Звук вёл аудиопоток («звук в фоне»), а это видео открыли снова — возвращаем
      // картинку и звук видео-плееру.
      if (_audioActive) await _returnToVideo();
      notifyListeners();
      return;
    }

    // Звук ведёт аудиопоток (режим «звук в фоне») — следующий ролик грузим в него,
    // не трогая видео-плеер.
    if (_audioActive && keepAudioEngine && !force) {
      await _loadInAudioEngine(video, playlist: playlist, index: index);
      return;
    }

    await _disposeCurrent();
    // Только после сохранения позиции прошлого ролика по режиму его альбома.
    if (albumId != null) _sourceAlbumId = albumId;
    currentVideo = video;
    this.playlist = playlist;
    currentIndex = index ?? 0;
    isLoading = true;
    hasError = false;
    isMinimized = false;
    notifyListeners();

    final file = File(video.filePath);
    if (!await file.exists()) {
      isLoading = false;
      hasError = true;
      notifyListeners();
      return;
    }

    controller = VideoPlayerController.file(file);
    await controller!.initialize();
    await controller!.setVolume(volume);
    _videoControllerVideoId = video.id;
    controller!.addListener(_onTick);

    activeRange = await _db.getDefaultRange(video.id!);
    skips = await _db.getSkipsForVideo(video.id!);
    pendingSkipStart = null;
    _lastSkipAt = null;
    adhocLoop = false;
    adhocStart = null;
    adhocEnd = null;
    _endHandled = false;
    pendingResumeChoice = null;

    final dur = controller!.value.duration;
    // В режиме музыки "продолжить с места остановки" вообще не действует —
    // ни сохранение, ни предложение резюме. Диапазон повтора (если задан)
    // при этом по-прежнему применяется, это отдельная фича, её не трогаем.
    final saved = _isMusic
        ? Duration.zero
        : Duration(milliseconds: video.lastPositionMs);
    final hasSavedPosition = saved > _resumeThreshold && saved < dur - _resumeThreshold;

    if (startAt != null) {
      // Возврат из фонового звука: продолжаем ровно с места, где остановился звук.
      await controller!.seekTo(startAt);
    } else if (activeRange != null && hasSavedPosition) {
      // И диапазон, и сохранённая позиция — не решаем молча, спрашиваем
      // пользователя (см. PlayerScreen). Пока не спросили — диапазон как
      // безопасный дефолт (уже подразумевает осознанный выбор пользователя).
      pendingResumeChoice = ResumeChoice(saved, activeRange!);
      await controller!.seekTo(activeRange!.start);
    } else if (activeRange != null) {
      // Сохранённый диапазон повтора — это осознанный выбор пользователя
      // (например, "пропускать заставку"), он приоритетнее обычного
      // "продолжить с места остановки".
      await controller!.seekTo(activeRange!.start);
    } else if (hasSavedPosition) {
      await controller!.seekTo(saved);
    }

    chewieController = ChewieController(
      videoPlayerController: controller!,
      autoPlay: autoPlay,
      looping: false,
      allowFullScreen: true,
      allowMuting: true,
      // Пункт «Громкость» в меню ⋮ плеера — работает и в полноэкранном режиме,
      // где наш обычный ползунок под видео не виден (там только вкл/выкл звука).
      additionalOptions: (context) => <OptionItem>[
        OptionItem(
          // Параметр необязательный: в разных версиях chewie onTap либо без
          // аргументов, либо получает BuildContext — так подходит и то, и другое.
          onTap: ([BuildContext? ctx]) => showVolumeDialog(ctx),
          iconData: Icons.volume_up,
          title: tr('Громкость'),
        ),
      ],
      showControlsOnInitialize: true,
      materialProgressColors: ChewieProgressColors(
        playedColor: const Color(0xFF7C5CFC),
        handleColor: const Color(0xFF7C5CFC),
        backgroundColor: const Color(0xFF2A2A38),
        bufferedColor: const Color(0xFF3D2E80),
      ),
    );

    isLoading = false;
    notifyListeners();
    _syncPipState();
  }

  void _onTick() {
    final ctrl = controller;
    if (_audioActive || ctrl == null || !ctrl.value.isInitialized) return;
    // Системная кнопка mute в chewie меняет громкость контроллера — держим
    // ползунок в соответствии с ней.
    if (ctrl.value.volume != volume) volume = ctrl.value.volume;
    _shadowSync(ctrl);
    _tick(ctrl.value.position, ctrl.value.duration, ctrl.value.isPlaying,
        seek: (d) => ctrl.seekTo(d), play: () => ctrl.play());
  }

  /// Один и тот же разбор позиции для видео-плеера и фонового аудио-движка:
  /// пропуски, диапазон повтора, конец видео → следующее.
  void _tick(Duration pos, Duration dur, bool playing, {
    required Future<void> Function(Duration) seek,
    required Future<void> Function() play,
  }) {
    // Пропуск обрабатываем ДО логики диапазона/конца видео: если сейчас
    // перемотали, остальное в этот тик не нужно — позиция уже другая.
    if (_applySkips(seek, pos, dur)) {
      notifyListeners();
      return;
    }

    if (isLoopActive) {
      final end = effectiveEnd == Duration.zero ? dur : effectiveEnd;
      if (pos >= end - const Duration(milliseconds: 150)) {
        if (endBehavior == 'next' && hasNext) {
          // Тик приходит каждые 200–500 мс, пока грузится следующее — без защёлки
          // playNext() запускался бы по нескольку раз и перескакивал ролики.
          if (!_endHandled) {
            _endHandled = true;
            playNext();
          }
        } else if (endBehavior == 'next' && !hasNext &&
            playlist != null && playlist!.length > 1) {
          // "Затем следующее" на ПОСЛЕДНЕМ видео плейлиста/альбома — следующего
          // нет, по кругу переходим на первое (та же логика, что и для видео
          // без диапазона повтора).
          if (!_endHandled) {
            _endHandled = true;
            playFirst();
          }
        } else {
          seek(effectiveStart);
          if (!playing) play();
        }
      }
      // Раньше при активном диапазоне повтора сюда не доходило ни обновление
      // уведомления, ни экранного wakelock — значок и позиция в уведомлении «застывали».
      _syncWakelock();
      _syncPipState();
      return;
    }

    if (!_endHandled && dur > Duration.zero &&
        pos >= dur - const Duration(milliseconds: 300) &&
        !playing) {
      _endHandled = true;
      // Досмотрено до конца — сохранённая позиция теряет смысл (нечего
      // "продолжать"), сбрасываем её, а не оставляем зависшей у самого
      // конца или на месте, где остановились в прошлый раз до этого.
      final finishedVideo = currentVideo;
      if (finishedVideo?.id != null) {
        _db.updateLastPosition(finishedVideo!.id!, 0);
      }
      if (hasNext) {
        playNext();
      } else if (playlist != null && playlist!.length > 1) {
        // Последнее видео в плейлисте/альбоме закончилось. isLoopActive
        // уже проверен выше (return сработал бы раньше) — значит на этом
        // видео повторение не включено, и по кругу переходим на первое.
        playFirst();
      }
    }

    _syncWakelock();
    _syncPipState();
    _maybeSavePosition(pos, dur);
  }

  /// Если позиция попала в пропуск — перематывает на его конец. Возвращает
  /// true, если перемотка была. Соседние/пересекающиеся пропуски склеиваются
  /// (перематываем сразу за последний из цепочки).
  bool _applySkips(Future<void> Function(Duration) seek, Duration pos, Duration dur) {
    if (!skipsEnabled || skips.isEmpty) return false;
    // Пауза после прошлого пропуска — чтобы не зациклиться, пока перемотка
    // ещё не отразилась в position.
    final now = DateTime.now();
    if (_lastSkipAt != null &&
        now.difference(_lastSkipAt!) < const Duration(milliseconds: 800)) {
      return false;
    }
    Duration? target;
    for (final s in skips) {
      if (pos >= s.start && pos < s.end && (target == null || s.end > target)) {
        target = s.end;
      }
    }
    if (target == null) return false;
    var extended = true;
    while (extended) {
      extended = false;
      for (final s in skips) {
        if (target! >= s.start && target < s.end) {
          target = s.end;
          extended = true;
        }
      }
    }
    _lastSkipAt = now;
    final Duration to = target!;
    // Пропуск до самого конца — не уходим за длительность, иначе плеер
    // может не отработать завершение видео штатно.
    final safeEnd = dur - const Duration(milliseconds: 200);
    seek(to >= dur && safeEnd > Duration.zero ? safeEnd : to);
    return true;
  }

  /// Добавляет пропуск [start]–[end]. Возвращает текст ошибки или null, если
  /// всё сохранено.
  Future<String?> addSkip(Duration start, Duration end) async {
    final video = currentVideo;
    final ctrl = controller;
    if (video?.id == null || ctrl == null) return tr('Видео не загружено');
    final dur = ctrl.value.duration;
    final clampedEnd = end > dur ? dur : end;
    if (clampedEnd - start < const Duration(milliseconds: 500)) {
      return tr('Пропуск слишком короткий — конец должен быть позже начала');
    }
    await _db.createSkip(SkipSegment(
      videoId: video!.id!,
      startMs: start.inMilliseconds,
      endMs: clampedEnd.inMilliseconds,
    ));
    skips = await _db.getSkipsForVideo(video.id!);
    notifyListeners();
    return null;
  }

  Future<void> removeSkip(SkipSegment skip) async {
    final video = currentVideo;
    if (skip.id == null || video?.id == null) return;
    await _db.deleteSkip(skip.id!);
    skips = await _db.getSkipsForVideo(video!.id!);
    notifyListeners();
  }

  void setSkipsEnabled(bool enabled) {
    skipsEnabled = enabled;
    notifyListeners();
  }

  void startMarkingSkip() {
    final ctrl = controller;
    if (ctrl == null) return;
    pendingSkipStart = ctrl.value.position;
    notifyListeners();
  }

  void cancelMarkingSkip() {
    pendingSkipStart = null;
    notifyListeners();
  }

  /// Сохраняет позицию не чаще раза в 5 секунд — на каждый тик было бы
  /// слишком часто для записи на диск. Не сохраняем совсем в начале/конце
  /// ролика — нет смысла запоминать "продолжить с 0:02" или с последней секунды.
  void _maybeSavePosition(Duration pos, Duration dur) {
    if (_isMusic) return;
    final video = currentVideo;
    if (video?.id == null) return;
    if (pos <= _resumeThreshold || pos >= dur - _resumeThreshold) return;
    final now = DateTime.now();
    if (_lastPositionSaveTime != null &&
        now.difference(_lastPositionSaveTime!) < const Duration(seconds: 5)) {
      return;
    }
    _lastPositionSaveTime = now;
    _db.updateLastPosition(video!.id!, pos.inMilliseconds);
  }

  Future<void> playNext() async {
    if (!hasNext) return;
    currentIndex++;
    final next = playlist![currentIndex];
    // Сохраняем режимы сворачивания при автопереходе — если играли в фоне,
    // следующее видео должно так же продолжить играть в фоне, а не всплыть
    // на экран/сброситься.
    final wasBackgroundAudio = isBackgroundAudio;
    final wasMinimized = isMinimized;
    _beginTransition(next);
    await loadAndPlay(next, playlist: playlist, index: currentIndex, keepAudioEngine: true);
    if (wasBackgroundAudio) {
      isBackgroundAudio = true;
      _preparing = _prepareAudio(next);
      _startShadow();
      _syncPipState();
    }
    if (wasMinimized) {
      isMinimized = true;
      notifyListeners();
    }
  }

  /// «Предыдущее»: как в большинстве плееров — если уже проиграно больше 3 секунд,
  /// начинаем текущее заново, иначе переходим к предыдущему в плейлисте.
  Future<void> playPrevious() async {
    final position = _audioActive
        ? (_audio?.position ?? Duration.zero)
        : (controller?.value.position ?? Duration.zero);
    final restartAt = activeRange?.start ?? Duration.zero;
    if (position > const Duration(seconds: 3) || !hasPrevious) {
      if (_audioActive) {
        await _audio?.seek(restartAt);
      } else {
        await controller?.seekTo(restartAt);
      }
      return;
    }
    currentIndex--;
    final prev = playlist![currentIndex];
    final wasBackgroundAudio = isBackgroundAudio;
    final wasMinimized = isMinimized;
    _beginTransition(prev);
    await loadAndPlay(prev, playlist: playlist, index: currentIndex, keepAudioEngine: true);
    if (wasBackgroundAudio) {
      isBackgroundAudio = true;
      _preparing = _prepareAudio(prev);
      _startShadow();
      _syncPipState();
    }
    if (wasMinimized) {
      isMinimized = true;
      notifyListeners();
    }
  }

  /// Перемотка на позицию (одинаково для видео и для фонового аудио).
  Future<void> seekTo(Duration position) async {
    if (_audioActive) {
      await _audio?.seek(position);
    } else {
      await controller?.seekTo(position);
    }
  }

  Future<void> playFirst() async {
    if (playlist == null || playlist!.isEmpty) return;
    final first = playlist![0];
    // Сохраняем режимы сворачивания при автопереходе — так же, как playNext.
    final wasBackgroundAudio = isBackgroundAudio;
    final wasMinimized = isMinimized;
    _beginTransition(first);
    await loadAndPlay(first, playlist: playlist, index: 0, keepAudioEngine: true);
    if (wasBackgroundAudio) {
      isBackgroundAudio = true;
      _preparing = _prepareAudio(first);
      _startShadow();
      _syncPipState();
    }
    if (wasMinimized) {
      isMinimized = true;
      notifyListeners();
    }
  }

  /// Явное «играть» (кнопка уведомления / гарнитура): если уже играет — ничего не делает.
  void play() {
    if (!isPlaying) togglePlayPause();
  }

  /// Явная «пауза»: если уже на паузе — ничего не делает.
  void pause() {
    if (isPlaying) {
      togglePlayPause();
    } else {
      _syncPipState(); // значок мог отстать — просто поправляем его
    }
  }

  void togglePlayPause() {
    if (_audioActive) {
      final audio = _audio;
      if (audio == null) return;
      if (audio.playing) {
        audio.pause();
        final video = currentVideo;
        if (!_isMusic && video?.id != null) {
          _db.updateLastPosition(video!.id!, audio.position.inMilliseconds);
        }
      } else {
        // Фокус могли отобрать (звонок, другой плеер) — берём заново, затем играем.
        _setAudioSessionActive(true).whenComplete(() { audio.play(); });
      }
      notifyListeners();
      _syncPipState();
      return;
    }
    if (controller == null) return;
    if (controller!.value.isPlaying) {
      controller!.pause();
      if (!_isMusic) {
        final video = currentVideo;
        final pos = controller!.value.position;
        if (video?.id != null) _db.updateLastPosition(video!.id!, pos.inMilliseconds);
      }
    } else {
      controller!.play();
    }
    notifyListeners();
    _syncWakelock();
    _syncPipState();
  }

  /// Держит экран включённым, пока видео реально играет (не только в
  /// режиме "фоновый звук") — иначе при просмотре без касаний экрана
  /// срабатывает обычная блокировка телефона и видео/звук останавливаются.
  /// Не связан с CPU-wakelock фонового сервиса — это отдельная защита
  /// (см. BackgroundPlaybackService), нужная именно для игры с потухшим
  /// экраном, где держать экран включённым как раз не нужно.
  void _syncWakelock() {
    final shouldBeOn = isPlaying;
    if (shouldBeOn == _wakelockOn) return;
    _wakelockOn = shouldBeOn;
    if (shouldBeOn) {
      WakelockPlus.enable();
    } else {
      WakelockPlus.disable();
    }
  }

  void skipForward(Duration amount) {
    if (_audioActive) {
      final audio = _audio;
      if (audio == null) return;
      final dur = audio.duration ?? Duration.zero;
      final target = audio.position + amount;
      audio.seek(dur > Duration.zero && target > dur ? dur : target);
      return;
    }
    final ctrl = controller;
    if (ctrl == null) return;
    final target = ctrl.value.position + amount;
    final dur = ctrl.value.duration;
    ctrl.seekTo(target > dur ? dur : target);
  }

  // Текущая позиция/длительность/скорость — для ползунка в уведомлении. Источник —
  // тот движок, который сейчас ведёт звук.
  Duration get _curPos => _audioActive
      ? (_audio?.position ?? Duration.zero)
      : (controller?.value.position ?? Duration.zero);
  Duration get _curDur {
    final d = _audioActive ? _audio?.duration : null;
    return d ?? controller?.value.duration ?? Duration.zero;
  }

  double get _curSpeed =>
      _audioActive ? (_audio?.speed ?? 1.0) : (controller?.value.playbackSpeed ?? 1.0);

  void _syncPipState() {
    final video = currentVideo;
    final title = video?.title ?? 'VideoVault';
    final aspect = controller?.value.aspectRatio;
    // Новый ролик действительно заиграл — защёлка автоперехода больше не нужна.
    if (_autoAdvancing && isPlaying && video?.id != null && video!.id == _transitionTargetId) {
      _autoAdvancing = false;
      _transitionTimer?.cancel();
    }
    // На время автоперехода показываем «играет», а не мигаем значком паузы.
    final playing = isPlaying || _autoAdvancing;
    PipService.instance.updateState(
      isPlaying: playing, hasNext: hasNext, title: title, aspectRatio: aspect);
    if (isBackgroundAudio) {
      PipService.instance.updateBackgroundNotification(
        title: title,
        isPlaying: playing,
        artPath: video?.thumbnailPath,
        positionMs: _curPos.inMilliseconds,
        durationMs: _curDur.inMilliseconds,
        speed: _curSpeed,
      );
    }
  }

  // ── Диапазоны повтора: применение "на лету" (без сохранения) ───────────

  void setAdhocRange(Duration start, Duration end) {
    activeRange = null;
    adhocLoop = true;
    adhocStart = start;
    adhocEnd = end;
    notifyListeners();
  }

  void clearRange() {
    activeRange = null;
    adhocLoop = false;
    adhocStart = null;
    adhocEnd = null;
    notifyListeners();
  }

  Future<void> applyRange(RepeatRange range) async {
    activeRange = range;
    adhocLoop = false;
    adhocStart = null;
    adhocEnd = null;
    await controller?.seekTo(range.start);
    notifyListeners();
  }

  // ── Мини-плеер внутри приложения ─────────────────────────────────────

  void minimize() {
    if (controller == null) return;
    isMinimized = true;
    notifyListeners();
  }

  void restore() {
    isMinimized = false;
    notifyListeners();
  }

  // ── Полностью фоновое воспроизведение (со звуком, без окна) ────────────
  //
  // Запускает foreground-сервис с уведомлением. У сервиса теперь ДВЕ задачи
  // (см. BackgroundPlaybackService.kt): не дать системе убить процесс, И
  // не дать системе усыпить CPU после выключения экрана через свой
  // собственный PARTIAL_WAKE_LOCK — именно это раньше не давало звуку
  // играть за пределами приложения. Экранный WakelockPlus (_syncWakelock)
  // тут ни при чём: он держит ЭКРАН включённым, а в фоне экран как раз
  // должен иметь возможность потухнуть.

  Future<void> enableBackgroundAudio() async {
    if (controller == null || currentVideo == null) return;
    isBackgroundAudio = true;
    isMinimized = false; // мини-окно не нужно — работаем полностью в фоне
    _preparing = _prepareAudio(currentVideo!);
    notifyListeners();
    await PipService.instance.startBackgroundPlayback(
      title: currentVideo!.title,
      isPlaying: isPlaying,
      artPath: currentVideo!.thumbnailPath,
      positionMs: _curPos.inMilliseconds,
      durationMs: _curDur.inMilliseconds,
      speed: _curSpeed,
    );
    // Звук передаём аудиопотоку СРАЗУ, пока приложение ещё на экране: плеер закрывается,
    // видео не видно, а система ничего не останавливает. Раньше передача шла в момент ухода
    // из приложения и гонялась с остановкой видео-плеера системой — отсюда слышимая пауза.
    // Теперь при сворачивании со звуком уже не происходит ничего.
    // Аудиопоток сперва запускается «тенью» (без звука), затем только включается громкость.
    // Дожидаемся конца передачи: вызывающий экран закрывается уже после неё.
    await _startShadow();
    _captureLeaveState();
    await _switchToAudioEngine();
  }

  Future<void> disableBackgroundAudio() async {
    if (!isBackgroundAudio) return;
    isBackgroundAudio = false;
    if (!_audioActive) {
      _stopShadow();
      try { await _audio?.pause(); } catch (_) {}
    }
    notifyListeners();
    await PipService.instance.stopBackgroundPlayback();
  }

  Future<void> close() async {
    _autoAdvancing = false;
    _transitionTimer?.cancel();
    if (isBackgroundAudio) {
      await PipService.instance.stopBackgroundPlayback();
    }
    await _disposeCurrent();
    notifyListeners();
  }

  Future<void> _disposeCurrent() async {
    final video = currentVideo;
    final ctrl = controller;
    if (!_isMusic &&
        video?.id != null && ctrl != null && ctrl.value.isInitialized) {
      final pos = ctrl.value.position;
      final dur = ctrl.value.duration;
      if (pos > _resumeThreshold && pos < dur - _resumeThreshold) {
        await _db.updateLastPosition(video!.id!, pos.inMilliseconds);
      }
    }
    cancelSleepTimer();
    await _stopAudioEngine();
    skips = [];
    pendingSkipStart = null;
    controller?.removeListener(_onTick);
    chewieController?.dispose();
    await controller?.dispose();
    controller = null;
    chewieController = null;
    _videoControllerVideoId = null;
    currentVideo = null;
    playlist = null;
    currentIndex = 0;
    isMinimized = false;
    isBackgroundAudio = false;
    activeRange = null;
    adhocLoop = false;
    adhocStart = null;
    adhocEnd = null;
    if (_wakelockOn) {
      _wakelockOn = false;
      await WakelockPlus.disable();
    }
  }

  // ── Громкость ────────────────────────────────────────────────────────

  void setVolume(double v) {
    volume = v.clamp(0.0, 1.0).toDouble();
    controller?.setVolume(volume);
    // Пока аудиоплеер идёт «тенью» (без звука), его громкость не трогаем.
    if (_audioActive) _audio?.setVolume(volume);
    notifyListeners();
  }

  // ── Фоновый звук: передача между video_player и just_audio ───────────

  /// Пользователь уходит из приложения (Домой / недавние). Передаём звук
  /// аудиоплееру сразу, пока видео-плеер ещё играет: плагин остановит его
  /// только когда окно полностью закроется.
  void _onUserLeaveHint() {
    if (!isBackgroundAudio || _audioActive) return;
    _captureLeaveState();
    _switchToAudioEngine();
  }

  void _captureLeaveState() {
    final ctrl = controller;
    if (ctrl != null && ctrl.value.isInitialized) {
      _playingAtLeave = ctrl.value.isPlaying;
      _positionAtLeave = ctrl.value.position;
      _leaveWatch = Stopwatch()..start();
    }
  }

  /// Передать звук аудиоплееру ПРЯМО СЕЙЧАС, пока приложение ещё на экране. Нужно, когда
  /// приложение сворачивается программно (настройка «Сворачивать приложение сразу»):
  /// системного сигнала «пользователь уходит» в этом случае нет.
  Future<void> prepareLeaveApp() async {
    if (!isBackgroundAudio || _audioActive) return;
    if (_switchFuture != null) return _switchFuture!; // передача уже идёт — ждём её
    await _startShadow(); // если ещё не успел — дожидаемся, чтобы не было «холодного» старта
    _captureLeaveState();
    await _switchToAudioEngine();
  }

  // ── Аудиопоток-«тень» ─────────────────────────────────────────────────
  // Пока включён режим «звук в фоне», аудиоплеер (just_audio) играет тот же файл синхронно
  // с видео, но с нулевой громкостью. При сворачивании ничего не запускается и не
  // перематывается — видео замолкает, а аудиопоток просто получает громкость, поэтому
  // паузы нет (так же, как у музыкальных плееров: звук отдельно от картинки).
  bool _shadowActive = false;
  Future<void>? _shadowFuture;
  Timer? _shadowTimer;
  Duration? _shadowLastPos;
  DateTime? _shadowLastAt;

  Future<void> _startShadow() => _shadowFuture ??=
      _doStartShadow().whenComplete(() => _shadowFuture = null);

  Future<void> _doStartShadow() async {
    if (!isBackgroundAudio || _audioActive || _audioSwitching || _shadowActive) return;
    final ctrl = controller;
    final video = currentVideo;
    if (ctrl == null || video == null || !ctrl.value.isInitialized) return;
    try {
      final audio = _ensureAudio();
      await _preparing;
      if (_preparedAudioVideoId != video.id) {
        _preparing = _prepareAudio(video);
        await _preparing;
      }
      // Пока готовились, могло смениться видео или звук уже ушёл в аудиоплеер.
      if (!isBackgroundAudio || _audioActive || _audioSwitching || currentVideo?.id != video.id) return;
      await audio.setVolume(0);
      await audio.setSpeed(ctrl.value.playbackSpeed);
      final vp = (await ctrl.position) ?? ctrl.value.position;
      // +60 мс — на запуск самого аудиоплеера.
      await audio.seek(vp + const Duration(milliseconds: 60));
      _shadowLastPos = null;
      _shadowActive = true;
      if (ctrl.value.isPlaying) audio.play(); // Future ждёт конца — не await
      _shadowTimer?.cancel();
      _shadowTimer = Timer.periodic(const Duration(seconds: 2), (_) => _shadowDriftCheck());
    } catch (_) {
      _shadowActive = false;
    }
  }

  void _stopShadow() {
    _shadowActive = false;
    _shadowTimer?.cancel();
    _shadowTimer = null;
    _shadowLastPos = null;
  }

  /// Вызывается на каждом тике видео: повторяет за видео паузу/плей, скорость и
  /// перемотки (мелкий дрейф подправляет таймер раз в 2 с).
  void _shadowSync(VideoPlayerController ctrl) {
    final audio = _audio;
    if (!_shadowActive || _audioActive || _audioSwitching || audio == null) return;
    final v = ctrl.value;
    try {
      final ended = audio.processingState == ProcessingState.completed;
      if (v.isPlaying && !audio.playing && !ended) {
        audio.play();
      } else if (!v.isPlaying && audio.playing) {
        audio.pause();
      }
      if ((audio.speed - v.playbackSpeed).abs() > 0.001) audio.setSpeed(v.playbackSpeed);
      final now = DateTime.now();
      final last = _shadowLastPos;
      final lastAt = _shadowLastAt;
      if (last != null && lastAt != null) {
        final expected = last +
            (v.isPlaying ? now.difference(lastAt) * v.playbackSpeed : Duration.zero);
        // Скачок позиции (перемотка, повтор диапазона, пропуск рекламы) — тень за ним.
        if ((v.position - expected).abs() > const Duration(milliseconds: 1500)) {
          audio.seek(v.position);
        }
      }
      _shadowLastPos = v.position;
      _shadowLastAt = now;
    } catch (_) {}
  }

  Future<void> _shadowDriftCheck() async {
    final audio = _audio;
    final ctrl = controller;
    if (!_shadowActive || _audioActive || _audioSwitching || audio == null ||
        ctrl == null || !ctrl.value.isInitialized || !ctrl.value.isPlaying) return;
    try {
      // position у video_player обновляется раз в ~0,5 с — для точной сверки спрашиваем плагин.
      final vp = await ctrl.position;
      if (vp == null || !_shadowActive || _audioActive) return;
      if ((audio.position - vp).abs() > const Duration(milliseconds: 200)) {
        await audio.seek(vp + const Duration(milliseconds: 40));
      }
    } catch (_) {}
  }

  void _onPipChanged(bool inPip) {
    if (inPip && _audioActive) _returnToVideo();
  }

  void _onLifecycle(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.inactive:
        // Запоминаем состояние ДО того, как плагин успеет остановить плеер.
        final ctrl = controller;
        if (!_audioActive && ctrl != null && ctrl.value.isInitialized) {
          _playingAtLeave = ctrl.value.isPlaying;
          _positionAtLeave = ctrl.value.position;
          _leaveWatch = Stopwatch()..start();
        }
        // Заранее открываем файл в аудиоплеере (обычно к моменту hidden/paused уже готов).
        if (isBackgroundAudio && !_audioActive && currentVideo != null) {
          _preparing = _prepareAudio(currentVideo!);
        }
        break;
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        _switchToAudioEngine();
        break;
      case AppLifecycleState.resumed:
        if (returnOnResume) {
          returnOnResume = false;
          _returnToVideo();
          break;
        }
        // Звук остаётся у аудиопотока и после возврата в приложение (видео сейчас не
        // на экране). К видео он вернётся, когда пользователь снова откроет плеер
        // (loadAndPlay) или включится PiP (_onPipChanged).
        break;
      case AppLifecycleState.detached:
        break;
    }
  }

  Future<void>? _switchFuture;

  /// Передать звук аудиоплееру. Параллельные вызовы (по тапу, по userLeaveHint, при
  /// программном сворачивании) получают один и тот же Future и не дублируют передачу.
  Future<void> _switchToAudioEngine() =>
      _switchFuture ??= _doSwitchToAudioEngine().whenComplete(() => _switchFuture = null);

  Future<void> _doSwitchToAudioEngine() async {
    if (!isBackgroundAudio || _audioActive || _audioSwitching) return;
    final video = currentVideo;
    final ctrl = controller;
    if (video == null || ctrl == null || !ctrl.value.isInitialized) return;
    final playing = _playingAtLeave || ctrl.value.isPlaying;
    var pos = ctrl.value.position;
    if (_positionAtLeave > pos) pos = _positionAtLeave;
    // Нет сигнала userLeaveHint (его таймер не запускали) — компенсировать нечего.
    if (_leaveWatch == null) _leaveWatch = Stopwatch()..start();
    _audioSwitching = true;
    try {
      final audio = _ensureAudio();
      await _audioPosSub?.cancel();
      await _audioStateSub?.cancel();
      // Файл обычно уже открыт заранее (_prepareAudio) — тогда остаётся только
      // перемотать и включить, и «дырка» в звуке почти незаметна.
      await _preparing;
      if (_preparedAudioVideoId != video.id) {
        await audio.setFilePath(video.filePath);
        _preparedAudioVideoId = video.id;
      }
      final wasShadow = _shadowActive;
      _stopShadow();
      if (wasShadow) {
        // БЫСТРЫЙ ПУТЬ: аудиопоток уже идёт синхронно с видео без звука — запускать и
        // перематывать нечего, только включаем громкость и глушим видео.
        var vp = (await ctrl.position) ?? ctrl.value.position;
        if (playing) {
          // Пока аудиоплеер не заиграл на самом деле, слышно видео: иначе после
          // play()/seek() получается дырка, пока он заполняет буфер.
          if (!audio.playing) audio.play();
          await _waitAudioRunning(audio);
          vp = (await ctrl.position) ?? ctrl.value.position;
          // Подгоняем, пока звук ещё выключен. Второй заход учитывает, насколько
          // первый всё-таки отстал (время на перемотку у телефонов разное).
          var lead = const Duration(milliseconds: 80);
          for (var i = 0; i < 2 && (audio.position - vp).abs() > const Duration(milliseconds: 60); i++) {
            await audio.seek(vp + lead);
            await _waitAudioRunning(audio);
            vp = (await ctrl.position) ?? ctrl.value.position;
            lead += vp - audio.position;
          }
        } else {
          if (audio.playing) await audio.pause();
          await audio.seek(vp);
        }
        await audio.setSpeed(ctrl.value.playbackSpeed);
        _leaveWatch = null;
        _audioActive = true;
        _audioPosSub = audio.positionStream.listen(_onAudioTick);
        _audioStateSub = audio.playerStateStream.listen((_) => _onAudioTick(audio.position));
        await audio.setVolume(volume); // звук пошёл — сначала аудиопоток, потом глушим видео
        if (playing) await Future.delayed(const Duration(milliseconds: 30)); // короткое перекрытие
        await ctrl.setVolume(0);
        await ctrl.pause();
        if (playing) await _setAudioSessionActive(true);
      } else {
      await audio.setVolume(volume);
      await audio.setSpeed(ctrl.value.playbackSpeed); // скорость из меню ⋮ плеера
      // Пока готовили аудиоплеер, видео уже ушло вперёд — догоняем (иначе при
      // перекрытии был бы слышен эхо-сдвиг). Если видео на паузе — позицию не трогаем.
      var target = pos;
      if (playing) {
        target += (_leaveWatch?.elapsed ?? Duration.zero) + const Duration(milliseconds: 90);
        _leaveWatch = null; // одноразовая поправка — иначе при следующем сворачивании накопится лишнее
        final dur = audio.duration;
        if (dur != null && target > dur) target = dur;
      }
      await audio.seek(target);
      _audioActive = true;
      _audioPosSub = audio.positionStream.listen(_onAudioTick);
      _audioStateSub = audio.playerStateStream.listen((_) => _onAudioTick(audio.position));
      if (playing) {
        // Аудиофокус тут НЕ запрашивается (см. _ensureAudio), поэтому видео продолжает
        // звучать, пока аудиоплеер раскачивается.
        audio.play(); // Future завершается только по окончании — не ждём
        // Короткое перекрытие вместо провала: видео замолкает, только когда
        // аудиоплеер уже заиграл (на глаз/слух это ~150 мс одного и того же звука).
        await Future.delayed(const Duration(milliseconds: 150));
      }
      await ctrl.setVolume(0);
      await ctrl.pause();
      // Видео замолчало и отпустило фокус — теперь фокус берёт аудиоплеер (звонки,
      // другие плееры, отключение наушников обрабатываются как раньше).
      if (playing) await _setAudioSessionActive(true);
      }
    } catch (_) {
      // Не вышло запустить аудио-движок — остаёмся на video_player как раньше.
      _audioActive = false;
    } finally {
      _audioSwitching = false;
    }
    notifyListeners();
  }

  /// Ждёт, пока позиция аудиоплеера реально пойдёт вперёд (не дольше секунды).
  Future<void> _waitAudioRunning(AudioPlayer audio) async {
    final from = audio.position;
    final watch = Stopwatch()..start();
    while (watch.elapsedMilliseconds < 1000) {
      await Future.delayed(const Duration(milliseconds: 30));
      if (audio.processingState == ProcessingState.ready &&
          audio.position - from > const Duration(milliseconds: 60)) return;
    }
  }

  void _onAudioTick(Duration pos) {
    final audio = _audio;
    if (!_audioActive || _audioSwitching || audio == null) return;
    final dur = audio.duration ?? controller?.value.duration ?? Duration.zero;
    final completed = audio.processingState == ProcessingState.completed;
    final playing = audio.playing && !completed;
    _tick(pos, dur, playing,
        seek: (d) => audio.seek(d),
        play: () async { audio.play(); });
  }

  /// Следующий ролик, пока приложение в фоне: грузим его в аудио-движок
  /// (видео-плеер без поверхности всё равно не заиграет).
  Future<void> _loadInAudioEngine(Video video, {List<Video>? playlist, int? index}) async {
    final audio = _audio;
    if (audio == null) return;
    _audioSwitching = true;
    try {
      final file = File(video.filePath);
      if (!await file.exists()) return;
      // Видео-плеер от предыдущего ролика больше не нужен.
      controller?.removeListener(_onTick);
      chewieController?.dispose();
      await controller?.dispose();
      controller = null;
      chewieController = null;
      _videoControllerVideoId = null;

      currentVideo = video;
      this.playlist = playlist;
      currentIndex = index ?? 0;
      activeRange = video.id == null ? null : await _db.getDefaultRange(video.id!);
      skips = video.id == null ? [] : await _db.getSkipsForVideo(video.id!);
      pendingSkipStart = null;
      _lastSkipAt = null;
      adhocLoop = false;
      adhocStart = null;
      adhocEnd = null;
      _endHandled = false;
      pendingResumeChoice = null;

      await audio.setFilePath(video.filePath);
      _preparedAudioVideoId = video.id;
      final dur = audio.duration ?? Duration.zero;
      final saved = _isMusic
          ? Duration.zero
          : Duration(milliseconds: video.lastPositionMs);
      var start = Duration.zero;
      if (activeRange != null) {
        start = activeRange!.start;
      } else if (saved > _resumeThreshold && saved < dur - _resumeThreshold) {
        start = saved;
      }
      await audio.seek(start);
      await _setAudioSessionActive(true);
      audio.play();
      notifyListeners();
      _syncPipState();
    } catch (_) {
      hasError = true;
    } finally {
      _audioSwitching = false;
    }
  }

  /// Вернулись в приложение: звук передаём обратно видео-плееру с того же места.
  /// Приложение свернули кнопкой «звук в фоне», не закрывая плеер: при возврате
  /// сразу возвращаем картинку.
  bool returnOnResume = false;

  Future<void>? _returnFuture;
  Future<void> _returnToVideo() =>
      _returnFuture ??= _doReturnToVideo().whenComplete(() => _returnFuture = null);

  Future<void> _doReturnToVideo() async {
    // Вернулись, пока звук ещё передавался аудиоплееру — дожидаемся конца передачи,
    // иначе она завершилась бы уже после возврата и оставила приложение немым.
    for (var i = 0; i < 40 && _audioSwitching; i++) {
      await Future.delayed(const Duration(milliseconds: 50));
    }
    if (!_audioActive) return;
    final audio = _audio;
    final video = currentVideo;
    final pos = audio?.position ?? Duration.zero;
    final playing = (audio?.playing ?? false) &&
        audio?.processingState != ProcessingState.completed;
    final keepBackgroundAudio = isBackgroundAudio;
    final ctrl = controller;
    if (video != null && ctrl != null && _videoControllerVideoId == video.id && ctrl.value.isInitialized) {
      _audioSwitching = true; // тики обоих плееров на время передачи не нужны
      try {
        // Фокус отдаём заранее, чтобы запуск видео не поставил аудиоплеер на паузу.
        await _setAudioSessionActive(false);
        await ctrl.setVolume(0);
        await ctrl.setPlaybackSpeed(audio?.speed ?? 1.0);
        await ctrl.seekTo(audio?.position ?? pos);
        if (playing) {
          await ctrl.play();
          // Звук идёт из аудиоплеера, пока видео реально не поехало.
          final from = (await ctrl.position) ?? pos;
          final watch = Stopwatch()..start();
          while (watch.elapsedMilliseconds < 1000) {
            await Future.delayed(const Duration(milliseconds: 30));
            final now = await ctrl.position;
            if (now != null && now - from > const Duration(milliseconds: 60)) break;
          }
          final a = audio?.position;
          final v = await ctrl.position;
          if (a != null && v != null && (a - v).abs() > const Duration(milliseconds: 150)) {
            await ctrl.seekTo(a + const Duration(milliseconds: 60));
            await Future.delayed(const Duration(milliseconds: 100));
          }
        } else {
          await ctrl.pause();
        }
        await ctrl.setVolume(volume);
        await _stopAudioEngine(keepPrepared: true);
      } finally {
        _audioSwitching = false;
      }
      notifyListeners();
      // Снова пускаем беззвучный аудиопоток — следующее сворачивание опять без паузы.
      if (keepBackgroundAudio) _startShadow();
      return;
    }
    // Ролик сменился, пока играл только звук — видео-плеер создаём заново.
    await _stopAudioEngine(keepPrepared: true);
    if (video == null) return;
    await loadAndPlay(video,
        playlist: playlist, index: currentIndex,
        startAt: pos, autoPlay: playing, force: true);
    isBackgroundAudio = keepBackgroundAudio;
    notifyListeners();
    if (keepBackgroundAudio) _startShadow();
  }

  /// [keepPrepared] — при возврате из фона оставляем файл открытым (просто пауза),
  /// чтобы следующее сворачивание снова было без заметной «дырки». Если видео
  /// закрывают или сменили — полная остановка.
  Future<void> _stopAudioEngine({bool keepPrepared = false}) async {
    _stopShadow();
    _audioActive = false;
    await _audioPosSub?.cancel();
    await _audioStateSub?.cancel();
    _audioPosSub = null;
    _audioStateSub = null;
    try {
      if (keepPrepared) {
        await _audio?.pause();
      } else {
        _preparedAudioVideoId = null;
        await _audio?.stop();
      }
    } catch (_) {}
    // Фокус отдаём ДО того, как видео-плеер запросит свой (иначе мы бы «перебили» его).
    await _setAudioSessionActive(false);
  }

  bool _audioSessionHeld = false;

  /// Берёт/отдаёт аудиофокус Android вручную (just_audio этого больше не делает сам).
  /// «Отдать» без предварительного «взять» ничего не делает — чужой фокус не трогаем.
  Future<void> _setAudioSessionActive(bool active) async {
    if (!active && !_audioSessionHeld) return;
    try {
      final session = await AudioSession.instance;
      await session.setActive(active);
      _audioSessionHeld = active;
    } catch (_) {}
  }

  /// Открывает файл [video] в аудиоплеере заранее (без воспроизведения).
  Future<void> _prepareAudio(Video video) async {
    if (_preparedAudioVideoId == video.id || _audioActive) return;
    try {
      final audio = _ensureAudio();
      _preparedAudioVideoId = null;
      await audio.setFilePath(video.filePath);
      await audio.setVolume(volume);
      _preparedAudioVideoId = video.id;
    } catch (_) {
      _preparedAudioVideoId = null;
    }
  }

  // ── Таймер сна ───────────────────────────────────────────────────────
  // Ставит на паузу (не закрывает плеер) по истечении времени — чтобы
  // случайно не потерять место просмотра/не прервать фоновый звук совсем,
  // просто перестаёт играть дальше само по себе.

  void setSleepTimer(Duration duration) {
    _sleepTimer?.cancel();
    _sleepTimerEndsAt = DateTime.now().add(duration);
    sleepTimerRemaining = duration;
    notifyListeners();
    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final endsAt = _sleepTimerEndsAt;
      if (endsAt == null) return;
      final remaining = endsAt.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        controller?.pause();
        _audio?.pause();
        cancelSleepTimer();
        notifyListeners();
      } else {
        sleepTimerRemaining = remaining;
        notifyListeners();
      }
    });
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerEndsAt = null;
    sleepTimerRemaining = null;
  }
}

/// Передаёт события жизненного цикла приложения менеджеру (WidgetsBindingObserver
/// нельзя подмешать в ChangeNotifier-синглтон напрямую без лишних зависимостей).
class _LifecycleBridge with WidgetsBindingObserver {
  final PlaybackManager _manager;
  _LifecycleBridge(this._manager);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _manager._onLifecycle(state);
}
