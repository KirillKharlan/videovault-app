import 'package:flutter/services.dart';
import '../i18n/i18n.dart';

/// Обёртка над нативным MethodChannel для Picture-in-Picture (см. MainActivity.kt).
/// Реализация полностью нативная (без сторонних пакетов) — по официальной
/// документации Android: https://developer.android.com/develop/ui/views/picture-in-picture
class PipService {
  PipService._internal();
  static final PipService instance = PipService._internal();

  static const _channel = MethodChannel('com.videovault/pip');

  bool _isInPip = false;
  bool get isInPip => _isInPip;

  final List<void Function(bool isInPip)> _listeners = [];

  // Колбэки для кнопок действий в PiP-окне и в уведомлении фонового
  // воспроизведения. Регистрируются ОДИН РАЗ в PlaybackManager (не в
  // PlayerScreen!) — иначе после сворачивания в фон и закрытия экрана
  // плеера кнопки в уведомлении перестанут работать.
  void Function()? onPlayPauseAction;
  // Явные «играть» / «пауза» (кнопки уведомления и MediaSession) — в отличие от
  // переключателя не могут перевернуть состояние, если значок отстал от плеера.
  void Function()? onPlayAction;
  void Function()? onPauseAction;
  // Перемотка с ползунка в уведомлении (позиция в миллисекундах).
  void Function(int positionMs)? onSeekToAction;
  void Function()? onSkipNextAction;
  void Function()? onSkipPrevAction;
  void Function()? onForward10Action;
  void Function()? onStopAction;
  void Function()? onUserLeaveHint;

  void addListener(void Function(bool isInPip) listener) {
    _listeners.add(listener);
    if (_listeners.length == 1) {
      _channel.setMethodCallHandler(_handleMethodCall);
    }
  }

  void removeListener(void Function(bool isInPip) listener) {
    _listeners.remove(listener);
    if (_listeners.isEmpty) {
      _channel.setMethodCallHandler(null);
    }
  }

  Future<dynamic> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'onPipModeChanged':
        _isInPip = call.arguments as bool;
        for (final l in List.of(_listeners)) {
          l(_isInPip);
        }
        break;
      case 'pipAction_playPause':
        onPlayPauseAction?.call();
        break;
      case 'pipAction_play':
        onPlayAction?.call();
        break;
      case 'pipAction_pause':
        onPauseAction?.call();
        break;
      case 'pipAction_seekTo':
        final ms = call.arguments;
        if (ms is num) onSeekToAction?.call(ms.toInt());
        break;
      case 'pipAction_skipNext':
        onSkipNextAction?.call();
        break;
      case 'pipAction_skipPrev':
        onSkipPrevAction?.call();
        break;
      case 'pipAction_forward10':
        onForward10Action?.call();
        break;
      case 'pipAction_stop':
        onStopAction?.call();
        break;
      case 'userLeaveHint':
        onUserLeaveHint?.call();
        break;
    }
  }

  /// Обновляет состояние (играет/пауза, есть ли следующее видео, название,
  /// соотношение сторон текущего видео) — влияет на панель действий
  /// системного PiP, а также на форму самого PiP-окна, если оно уже открыто
  /// (важно при автопереходе между видео с разным соотношением сторон).
  String? _lastPipSignature;

  Future<void> updateState({
    required bool isPlaying,
    required bool hasNext,
    String? title,
    double? aspectRatio,
  }) async {
    // Менеджер зовёт это на каждый тик позиции — на нативную сторону шлём
    // только реальные изменения.
    final signature = '$isPlaying|$hasNext|$title|$aspectRatio';
    if (signature == _lastPipSignature) return;
    _lastPipSignature = signature;
    try {
      final args = <String, dynamic>{
        'isPlaying': isPlaying,
        'hasNext': hasNext,
        if (title != null) 'title': title,
      };
      if (aspectRatio != null) {
        final (num, den) = _ratioToFraction(aspectRatio);
        args['aspectNumerator'] = num;
        args['aspectDenominator'] = den;
      }
      await _channel.invokeMethod('updatePipState', args);
    } catch (_) {
      // Не критично — просто иконки в панели действий не обновятся идеально.
    }
  }

  // ── Фоновое воспроизведение (foreground service + уведомление) ─────────

  /// Подписи для уведомления фонового звука (его рисует нативный сервис):
  /// [подзаголовок, предыдущее, играть, пауза, следующее, стоп] на текущем языке.
  List<String> _notificationLabels() => [
        tr('VideoVault — играет в фоне'),
        tr('Предыдущее'),
        tr('Воспроизвести'),
        tr('Пауза'),
        tr('Следующее'),
        tr('Стоп'),
      ];

  // Последнее отправленное в уведомление: менеджер вызывает обновление на каждый
  // тик позиции, а перерисовывать уведомление нужно только при реальных изменениях.
  String? _lastBgSignature;
  // Что системе известно о позиции: она сама двигает ползунок в уведомлении, пока
  // «играет», поэтому позицию досылаем только при перемотке/смене трека.
  int _bgPosMs = 0;
  DateTime _bgPosAt = DateTime.now();
  bool _bgPlaying = false;
  double _bgSpeed = 1.0;

  Map<String, dynamic> _bgArgs({
    required String title,
    required bool isPlaying,
    String? artPath,
    required int positionMs,
    required int durationMs,
    required double speed,
  }) {
    _bgPosMs = positionMs;
    _bgPosAt = DateTime.now();
    _bgPlaying = isPlaying;
    _bgSpeed = speed;
    return {
      'title': title,
      'isPlaying': isPlaying,
      'artPath': artPath,
      'labels': _notificationLabels(),
      'positionMs': positionMs,
      'durationMs': durationMs,
      'speed': speed,
    };
  }

  Future<void> startBackgroundPlayback({
    required String title,
    required bool isPlaying,
    String? artPath,
    int positionMs = 0,
    int durationMs = 0,
    double speed = 1.0,
  }) async {
    _lastBgSignature = '$title|$isPlaying|$artPath|$durationMs|$speed';
    try {
      await _channel.invokeMethod('startBackgroundService', _bgArgs(
        title: title, isPlaying: isPlaying, artPath: artPath,
        positionMs: positionMs, durationMs: durationMs, speed: speed));
    } catch (_) {}
  }

  Future<void> updateBackgroundNotification({
    required String title,
    required bool isPlaying,
    String? artPath,
    int positionMs = 0,
    int durationMs = 0,
    double speed = 1.0,
  }) async {
    final signature = '$title|$isPlaying|$artPath|$durationMs|$speed';
    // Где ползунок должен быть сейчас по версии системы — если позиция ушла дальше
    // полутора секунд (перемотка, повтор диапазона, новый трек), досылаем её.
    final expected = _bgPlaying
        ? _bgPosMs + (DateTime.now().difference(_bgPosAt).inMilliseconds * _bgSpeed).round()
        : _bgPosMs;
    final jumped = (positionMs - expected).abs() > 1500;
    if (signature == _lastBgSignature && !jumped) return;
    _lastBgSignature = signature;
    try {
      await _channel.invokeMethod('updateBackgroundNotification', _bgArgs(
        title: title, isPlaying: isPlaying, artPath: artPath,
        positionMs: positionMs, durationMs: durationMs, speed: speed));
    } catch (_) {}
  }

  /// Свернуть приложение на рабочий стол (как кнопка «Домой»), не закрывая его.
  Future<void> moveToBackground() async {
    try {
      await _channel.invokeMethod('moveToBackground');
    } catch (_) {}
  }

  Future<void> stopBackgroundPlayback() async {
    _lastBgSignature = null;
    try {
      await _channel.invokeMethod('stopBackgroundService');
    } catch (_) {}
  }

  Future<bool> isPipSupported() async {
    try {
      final result = await _channel.invokeMethod<bool>('isPipSupported');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Включает/выключает автоматический вход в PiP при сворачивании приложения.
  /// [aspectRatio] — ширина/высота видео (например 16/9 или 9/16 для вертикальных).
  Future<void> setAutoEnter(bool enabled, {double aspectRatio = 16 / 9}) async {
    final (num, den) = _ratioToFraction(aspectRatio);
    try {
      await _channel.invokeMethod('setAutoEnter', {
        'enabled': enabled,
        'aspectNumerator': num,
        'aspectDenominator': den,
      });
    } catch (_) {
      // Не критично — просто автовход не сработает на этом устройстве.
    }
  }

  /// Немедленный ручной вход в PiP (например, по нажатию кнопки в приложении).
  Future<void> enterPip({double aspectRatio = 16 / 9}) async {
    final (num, den) = _ratioToFraction(aspectRatio);
    try {
      await _channel.invokeMethod('enterPip', {
        'aspectNumerator': num,
        'aspectDenominator': den,
      });
    } catch (_) {
      // Игнорируем — не все устройства поддерживают PiP.
    }
  }

  // ── Сохранение файла на устройство (нативный SAF-диалог) ────────────────
  //
  // Реализовано полностью нативно (Intent.ACTION_CREATE_DOCUMENT в
  // MainActivity.kt), без стороннего пакета — после нескольких подряд
  // ломавшихся релизов file_picker/file_saver было решено не зависеть от
  // непредсказуемых мажорных обновлений чужих пакетов для такой простой
  // задачи. Копирование байт идёт потоково на нативной стороне (файл не
  // грузится в Dart целиком).
  //
  // Возвращает true, если файл сохранён; false, если пользователь отменил
  // диалог выбора места. Бросает исключение при реальной ошибке записи.
  Future<bool> saveFileWithPicker({
    required String sourcePath,
    required String suggestedName,
    required String mimeType,
  }) async {
    final saved = await _channel.invokeMethod<bool>('saveFileWithPicker', {
      'sourcePath': sourcePath,
      'suggestedName': suggestedName,
      'mimeType': mimeType,
    });
    return saved ?? false;
  }

  /// Системный диалог «Выбрать файл». Возвращает путь к копии выбранного файла в
  /// кэше приложения или null, если пользователь отменил выбор.
  Future<String?> openFileWithPicker() async {
    return _channel.invokeMethod<String>('openFileWithPicker');
  }

  /// Android принимает соотношение как целочисленную дробь (Rational), а не double.
  /// Приводим aspectRatio (например 1.777...) к приближённой дроби num/den.
  (int, int) _ratioToFraction(double ratio) {
    if (ratio <= 0 || ratio.isNaN || ratio.isInfinite) return (16, 9);
    const scale = 1000;
    var num = (ratio * scale).round();
    var den = scale;
    final g = _gcd(num, den);
    if (g > 0) { num ~/= g; den ~/= g; }
    // Android ограничивает разумные пределы соотношения (примерно 1:2.39 — 2.39:1)
    if (num / den > 2.39) { num = 239; den = 100; }
    if (num / den < 1 / 2.39) { num = 100; den = 239; }
    return (num, den);
  }

  int _gcd(int a, int b) => b == 0 ? a : _gcd(b, a % b);
}
