import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:chewie/chewie.dart';
import 'package:video_player/video_player.dart';
import '../models/database.dart';
import '../services/download_service.dart';
import '../services/pip_service.dart';
import '../services/settings_service.dart';
import '../services/media_export_service.dart';
import '../widgets/video_actions_sheet.dart';
import '../widgets/video_albums_dialog.dart';
import '../services/playback_manager.dart';
import '../widgets/safe_bottom_sheet.dart';
import '../i18n/i18n.dart';

class PlayerScreen extends StatefulWidget {
  final Video video;
  final List<Video>? playlist;
  final int? initialIndex;
  /// Альбом, из которого открыто видео (null — общая библиотека).
  final int? albumId;

  const PlayerScreen({
    super.key,
    required this.video,
    this.playlist,
    this.initialIndex,
    this.albumId,
  });

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  final _db = AppDatabase();
  final _mgr = PlaybackManager.instance;

  bool _showVolumeSlider = false;
  double get _volume => _mgr.volume;
  bool _pipSupported = false;
  bool _isInPip = false;

  List<RepeatRange> _savedRanges = [];

  @override
  void initState() {
    super.initState();
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);

    _mgr.addListener(_onManagerChanged);
    PipService.instance.addListener(_onPipModeChanged);
    // Колбэки Play/Pause/Next/+10s/Stop теперь регистрируются один раз
    // в PlaybackManager (см. его конструктор) — работают даже когда этот
    // экран закрыт (мини-плеер, системный PiP, фоновый звук).

    _checkPipSupport();
    _startPlayback();
  }

  Future<void> _startPlayback() async {
    await _mgr.loadAndPlay(widget.video, playlist: widget.playlist, index: widget.initialIndex, albumId: widget.albumId ?? 0);
    await _loadRanges();
  }

  Future<void> _loadRanges() async {
    final vid = _mgr.currentVideo?.id;
    if (vid == null) return;
    final ranges = await _db.getRangesForVideo(vid);
    if (mounted) setState(() => _savedRanges = ranges);
  }

  Future<void> _checkPipSupport() async {
    final supported = await PipService.instance.isPipSupported();
    if (mounted) setState(() => _pipSupported = supported);
    _syncAutoEnterPip();
  }

  bool? _lastAutoEnterState;
  double? _lastAutoEnterAspect;

  /// Включает авто-вход в PiP при сворачивании приложения (нажатие Home/
  /// системная кнопка "назад" на главный экран), пока играет обычное видео.
  /// В режиме фонового звука PiP-окно не нужно — звук и так продолжится
  /// через foreground-сервис, поэтому там авто-вход выключаем.
  void _syncAutoEnterPip() {
    if (!_pipSupported) return;
    final shouldAutoEnter = !_mgr.isBackgroundAudio;
    final aspect = _effectivePipAspect();
    // _onManagerChanged дёргается на каждый тик плеера — не дёргаем канал
    // на нативную сторону, если состояние и так не поменялось.
    if (shouldAutoEnter == _lastAutoEnterState && aspect == _lastAutoEnterAspect) return;
    _lastAutoEnterState = shouldAutoEnter;
    _lastAutoEnterAspect = aspect;
    PipService.instance.setAutoEnter(shouldAutoEnter, aspectRatio: aspect);
  }

  void _onManagerChanged() {
    if (!mounted) return;
    setState(() {});
    // Видео сменилось (автопереход) — перечитываем список диапазонов для НОВОГО видео.
    _loadRanges();
    // Соотношение сторон могло смениться (портрет/пейзаж), либо включился/
    // выключился фоновый звук — держим авто-вход в PiP синхронизированным.
    _syncAutoEnterPip();
    _maybeShowResumeChoice();
  }

  /// Если у видео сохранены И диапазон повтора, И позиция остановки —
  /// спрашивает, что использовать. По умолчанию PlaybackManager уже
  /// перемотал на диапазон при загрузке — если выбрали "с места остановки",
  /// просто перематываем ещё раз поверх.
  void _maybeShowResumeChoice() {
    final choice = _mgr.pendingResumeChoice;
    if (choice == null) return;
    _mgr.pendingResumeChoice = null; // сразу гасим — не спрашивать повторно на след. тике
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final result = await showDialog<String>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          title: Text(tr('Продолжить просмотр?')),
          content: Text(trf('У этого видео есть и сохранённая позиция ({0}), и диапазон повтора ({1}). Что использовать?', [_fmt(choice.position), choice.range.rangeLabel])),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, 'range'),
              child: Text(tr('Диапазон')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, 'position'),
              child: Text(tr('С места остановки')),
            ),
          ],
        ),
      );
      if (result == 'position' && mounted) {
        await _mgr.controller?.seekTo(choice.position);
      }
      // result == 'range' (или диалог закрыли без выбора) — уже применено
      // по умолчанию при загрузке, ничего дополнительно делать не нужно.
    });
  }

  void _onPipModeChanged(bool isInPip) {
    if (mounted) setState(() => _isInPip = isInPip);
  }

  // ── Диапазоны повтора ────────────────────────────────────────────────────

  void _openRangeManagerSheet() {
    final dur = _mgr.controller?.value.duration ?? Duration.zero;
    if (dur == Duration.zero) return;

    showSafeModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => Padding(
          padding: const EdgeInsets.all(20),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr('Диапазоны повтора'), style: TextStyle(
                fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white)),
            const SizedBox(height: 4),
            Text(tr('Сохранённые отрезки этого видео. Один можно сделать "по умолчанию" — он будет включаться автоматически при каждом запуске этого видео.'),
                style: TextStyle(fontSize: 12, color: Colors.white54)),
            const SizedBox(height: 16),

            if (_savedRanges.isEmpty)
              Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text(tr('Пока нет сохранённых диапазонов'), style: TextStyle(color: Colors.white38)),
              ),

            ..._savedRanges.map((r) => Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E2A),
                borderRadius: BorderRadius.circular(10),
                border: r.isDefault ? Border.all(color: const Color(0xFF7C5CFC)) : null,
              ),
              child: Row(children: [
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Text(r.label, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13)),
                    if (r.isDefault) Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Icon(Icons.star, size: 14, color: const Color(0xFF7C5CFC)),
                    ),
                  ]),
                  Text('${r.rangeLabel} · ${r.endBehavior == "loop" ? "зациклить" : "затем следующее"}',
                      style: const TextStyle(color: Colors.white54, fontSize: 11)),
                ])),
                IconButton(
                  icon: const Icon(Icons.play_circle_outline, size: 20, color: Colors.white70),
                  tooltip: tr('Применить сейчас'),
                  onPressed: () async {
                    await _mgr.applyRange(r);
                    if (mounted) Navigator.pop(ctx);
                  },
                ),
                IconButton(
                  icon: Icon(r.isDefault ? Icons.star : Icons.star_border, size: 20,
                      color: r.isDefault ? const Color(0xFF7C5CFC) : Colors.white70),
                  tooltip: tr('Сделать по умолчанию'),
                  onPressed: () async {
                    await _db.setDefaultRange(r.videoId, r.isDefault ? null : r.id);
                    await _loadRanges();
                    setSheetState(() {});
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 20, color: Colors.redAccent),
                  onPressed: () async {
                    await _db.deleteRange(r.id!);
                    await _loadRanges();
                    setSheetState(() {});
                  },
                ),
              ]),
            )),

            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () {
                Navigator.pop(ctx);
                _openCreateRangeSheet();
              },
              icon: const Icon(Icons.add),
              label: Text(tr('Создать новый диапазон')),
            ),
            if (_mgr.isLoopActive) ...[
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: () { _mgr.clearRange(); Navigator.pop(ctx); },
                icon: const Icon(Icons.close, size: 16),
                label: Text(tr('Выключить повтор')),
                style: TextButton.styleFrom(foregroundColor: Colors.white54),
              ),
            ],
          ]),
        ),
      ),
    );
  }

  void _openCreateRangeSheet() {
    final dur = _mgr.controller?.value.duration ?? Duration.zero;
    if (dur == Duration.zero) return;

    double start = 0;
    double end = dur.inMilliseconds.toDouble();
    String behavior = 'loop';
    final labelCtrl = TextEditingController(text: trf('Диапазон {0}', [_savedRanges.length + 1]));
    bool setAsDefault = _savedRanges.isEmpty;

    showSafeModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => Padding(
          padding: EdgeInsets.only(
            left: 20, right: 20, top: 20,
            bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
          ),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr('Новый диапазон'), style: TextStyle(
                fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white)),
            const SizedBox(height: 16),
            TextField(
              controller: labelCtrl,
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(labelText: tr('Название')),
            ),
            const SizedBox(height: 16),
            Text('${_fmt(Duration(milliseconds: start.round()))} — ${_fmt(Duration(milliseconds: end.round()))}',
                style: const TextStyle(color: Color(0xFF7C5CFC), fontWeight: FontWeight.bold)),
            SliderTheme(
              data: SliderThemeData(
                activeTrackColor: const Color(0xFF7C5CFC),
                inactiveTrackColor: const Color(0xFF2A2A38),
                thumbColor: const Color(0xFF7C5CFC),
                rangeThumbShape: const RoundRangeSliderThumbShape(enabledThumbRadius: 8),
              ),
              child: RangeSlider(
                values: RangeValues(start, end),
                min: 0, max: dur.inMilliseconds.toDouble(),
                onChanged: (v) => setSheetState(() { start = v.start; end = v.end; }),
              ),
            ),
            const SizedBox(height: 8),
            Text(tr('По окончании диапазона:'), style: TextStyle(color: Colors.white54, fontSize: 12)),
            const SizedBox(height: 6),
            Row(children: [
              Expanded(child: ChoiceChip(
                label: Text(tr('Зациклить')),
                selected: behavior == 'loop',
                onSelected: (_) => setSheetState(() => behavior = 'loop'),
              )),
              const SizedBox(width: 8),
              Expanded(child: ChoiceChip(
                label: Text(tr('Следующее видео')),
                selected: behavior == 'next',
                onSelected: (_) => setSheetState(() => behavior = 'next'),
              )),
            ]),
            const SizedBox(height: 12),
            Row(children: [
              Checkbox(
                value: setAsDefault,
                activeColor: const Color(0xFF7C5CFC),
                onChanged: (v) => setSheetState(() => setAsDefault = v ?? false),
              ),
              Expanded(child: Text(tr('Включать автоматически при открытии этого видео'),
                  style: TextStyle(color: Colors.white70, fontSize: 12))),
            ]),
            const SizedBox(height: 12),
            ElevatedButton(
              onPressed: () async {
                final videoId = _mgr.currentVideo?.id;
                if (videoId == null) return;
                final range = RepeatRange(
                  videoId: videoId,
                  label: labelCtrl.text.trim().isEmpty ? tr('Без названия') : labelCtrl.text.trim(),
                  startMs: start.round(),
                  endMs: end.round(),
                  isDefault: setAsDefault,
                  endBehavior: behavior,
                );
                await _db.createRange(range);
                await _loadRanges();
                await _mgr.applyRange(range.copyWith());
                if (mounted) Navigator.pop(ctx);
              },
              child: Text(tr('Сохранить')),
            ),
          ]),
        ),
      ),
    );
  }

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  Future<void> _enterPipManually() async {
    final aspect = _effectivePipAspect();
    await PipService.instance.enterPip(aspectRatio: aspect);
  }

  /// "м:сс", "ч:мм:сс" или просто секунды -> Duration; null, если не разобрать.
  Duration? _parseTime(String raw) {
    final parts = raw.trim().split(':');
    if (parts.isEmpty || parts.length > 3) return null;
    final nums = <int>[];
    for (final p in parts) {
      final n = int.tryParse(p.trim());
      if (n == null || n < 0) return null;
      nums.add(n);
    }
    var seconds = 0;
    for (final n in nums) {
      seconds = seconds * 60 + n;
    }
    return Duration(seconds: seconds);
  }

  Future<void> _finishMarkingSkip() async {
    final start = _mgr.pendingSkipStart;
    final pos = _mgr.controller?.value.position;
    if (start == null || pos == null) return;
    // Если ушли назад от отмеченного начала — просто меняем границы местами.
    final a = start < pos ? start : pos;
    final b = start < pos ? pos : start;
    final error = await _mgr.addSkip(a, b);
    _mgr.cancelMarkingSkip();
    _showSnack(error ?? trf('Пропуск {0} — {1} добавлен', [_fmt(a), _fmt(b)]), isError: error != null);
  }

  void _showSkipsSheet() {
    showSafeModalBottomSheet(
      context: context,
      builder: (sheetCtx) => ListenableBuilder(
        listenable: _mgr,
        builder: (ctx, _) => Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
            child: Text(tr('Пропуски'), style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              tr('Участки, которые плеер проматывает сам — например, рекламу или '
              'заставку. Работают и с диапазоном повтора, и без него.'),
              style: TextStyle(color: Colors.white54, fontSize: 12),
            ),
          ),
          SwitchListTile(
            title: Text(tr('Пропускать автоматически')),
            subtitle: Text(tr('Можно выключить на время, не удаляя пропуски'),
                style: TextStyle(fontSize: 11)),
            value: _mgr.skipsEnabled,
            onChanged: _mgr.setSkipsEnabled,
          ),
          if (_mgr.skips.isEmpty)
            Padding(
              padding: EdgeInsets.all(16),
              child: Text(tr('Пропусков пока нет'), style: TextStyle(color: Colors.white38)),
            ),
          ..._mgr.skips.map((s) => ListTile(
                leading: const Icon(Icons.skip_next),
                title: Text('${_fmt(s.start)} — ${_fmt(s.end)}'),
                subtitle: Text(trf('{0} с', [s.length.inSeconds]), style: const TextStyle(fontSize: 11)),
                onTap: () {
                  // Показать место: перематываем чуть ДО пропуска, не внутрь него.
                  final back = s.start - const Duration(seconds: 3);
                  _mgr.controller?.seekTo(back < Duration.zero ? Duration.zero : back);
                  Navigator.pop(sheetCtx);
                },
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                  onPressed: () => _mgr.removeSkip(s),
                ),
              )),
          const Divider(height: 1, color: Color(0xFF2A2A38)),
          ListTile(
            leading: const Icon(Icons.add_circle_outline),
            title: Text(tr('Отметить пропуск на видео')),
            subtitle: Text(tr('Начало — текущая позиция, потом найдите конец'),
                style: TextStyle(fontSize: 11)),
            onTap: () {
              Navigator.pop(sheetCtx);
              _mgr.startMarkingSkip();
            },
          ),
          ListTile(
            leading: const Icon(Icons.edit_outlined),
            title: Text(tr('Ввести время вручную')),
            onTap: () {
              Navigator.pop(sheetCtx);
              _showManualSkipDialog();
            },
          ),
        ]),
      ),
    );
  }

  Future<void> _showManualSkipDialog() async {
    final startCtrl = TextEditingController();
    final endCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text(tr('Новый пропуск')),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
            controller: startCtrl,
            autofocus: true,
            keyboardType: TextInputType.datetime,
            decoration: InputDecoration(labelText: tr('Начало (м:сс)'), hintText: '1:30'),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: endCtrl,
            keyboardType: TextInputType.datetime,
            decoration: InputDecoration(labelText: tr('Конец (м:сс)'), hintText: '2:05'),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogCtx, false), child: Text(tr('Отмена'))),
          TextButton(onPressed: () => Navigator.pop(dialogCtx, true), child: Text(tr('Добавить'))),
        ],
      ),
    );
    if (ok != true) return;
    final start = _parseTime(startCtrl.text);
    final end = _parseTime(endCtrl.text);
    if (start == null || end == null) {
      _showSnack(tr('Не удалось разобрать время — формат м:сс, например 1:30'), isError: true);
      return;
    }
    final error = await _mgr.addSkip(start, end);
    _showSnack(error ?? trf('Пропуск {0} — {1} добавлен', [_fmt(start), _fmt(end)]), isError: error != null);
  }

  void _showSleepTimerPicker() {
    const presets = [15, 30, 45, 60];
    showSafeModalBottomSheet(
      context: context,
      builder: (sheetCtx) => Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(padding: EdgeInsets.all(16),
            child: Text(tr('Таймер сна'), style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold))),
        ...presets.map((mins) => ListTile(
              leading: const Icon(Icons.bedtime_outlined),
              title: Text(trf('{0} минут', [mins])),
              onTap: () {
                _mgr.setSleepTimer(Duration(minutes: mins));
                Navigator.pop(sheetCtx);
              },
            )),
        if (_mgr.sleepTimerRemaining != null)
          ListTile(
            leading: const Icon(Icons.close, color: Colors.redAccent),
            title: Text(tr('Отключить таймер'), style: TextStyle(color: Colors.redAccent)),
            onTap: () {
              _mgr.cancelSleepTimer();
              Navigator.pop(sheetCtx);
            },
          ),
      ]),
    );
  }

  void _minimizeInApp() {
    _minimizing = true;
    _mgr.minimize();
    Navigator.of(context).pop();
  }

  Future<void> _enableBackgroundAudio() async {
    await _mgr.enableBackgroundAudio();
    // Настройка «Сворачивать приложение сразу»: после закрытия плеера уходим на рабочий
    // стол. Звук передаём аудиоплееру ДО этого, пока приложение ещё на экране, — так
    // нет провала (системного сигнала «пользователь ушёл» при программном сворачивании нет).
    if (SettingsService.instance.backgroundLeavesApp) {
      // Плеер не закрываем: при возврате в приложение он откроется на текущем ролике.
      await _mgr.prepareLeaveApp();
      _mgr.returnOnResume = true;
      await PipService.instance.moveToBackground();
      return;
    }
    if (!mounted) return;
    _minimizing = true;
    Navigator.of(context).pop();
  }

  void _showExportOptions() {
    showSafeModalBottomSheet(
      context: context,
      builder: (_) => Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(padding: EdgeInsets.all(16),
            child: Text(tr('Экспортировать'), style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold))),
        ListTile(
          leading: const Icon(Icons.photo_library_outlined),
          title: Text(tr('Видео (MP4) в галерею')),
          onTap: () { Navigator.pop(context); _exportVideo(toGallery: true); },
        ),
        ListTile(
          leading: const Icon(Icons.folder_outlined),
          title: Text(tr('Видео (MP4) на устройство')),
          subtitle: Text(tr('Откроется системный диалог "Сохранить как"'),
              style: TextStyle(fontSize: 11)),
          onTap: () { Navigator.pop(context); _exportVideo(toGallery: false); },
        ),
        ListTile(
          leading: const Icon(Icons.music_note_outlined),
          title: Text(tr('Конвертировать в MP3')),
          subtitle: Text(tr('Извлечёт звук и сохранит на устройство'),
              style: TextStyle(fontSize: 11)),
          onTap: () { Navigator.pop(context); _exportAudio(); },
        ),
      ]),
    );
  }

  Future<void> _exportVideo({required bool toGallery}) async {
    final video = _mgr.currentVideo;
    if (video == null) return;

    final range = await _pickExportRange(video);
    if (range == 'cancelled') return; // диалог выбора отменили

    _showExportProgress(range == null ? tr('Сохраняем видео…') : tr('Обрезаем и сохраняем видео…'));
    try {
      String sourcePath = video.filePath;
      String fileName = video.filePath.split(Platform.pathSeparator).last;
      if (range is RepeatRange) {
        sourcePath = await MediaExportService.instance.trimVideo(
            video.filePath, range.start, range.end);
        fileName = sourcePath.split(Platform.pathSeparator).last;
      }

      if (toGallery) {
        await MediaExportService.instance.saveVideoToGallery(sourcePath);
        _closeExportProgress();
        _showSnack(tr('Видео сохранено в галерею'));
      } else {
        final saved = await MediaExportService.instance.saveToDevice(sourcePath, fileName: fileName);
        _closeExportProgress();
        _showSnack(saved ? tr('Видео сохранено на устройство') : tr('Сохранение отменено'));
      }
    } catch (e) {
      _closeExportProgress();
      _showSnack(trf('Не удалось экспортировать: {0}', [e]), isError: true);
    }
  }

  Future<void> _exportAudio() async {
    final video = _mgr.currentVideo;
    if (video == null) return;

    final range = await _pickExportRange(video);
    if (range == 'cancelled') return; // диалог выбора отменили

    _showExportProgress(tr('Конвертируем в MP3…'));
    try {
      final start = range is RepeatRange ? range.start : null;
      final end = range is RepeatRange ? range.end : null;
      final mp3Path = await MediaExportService.instance.convertToMp3(
          video.filePath, start: start, end: end);
      final name = mp3Path.split(Platform.pathSeparator).last;
      final saved = await MediaExportService.instance.saveToDevice(mp3Path, fileName: name);
      _closeExportProgress();
      _showSnack(saved ? tr('MP3 сохранён на устройство') : tr('Сохранение отменено'));
    } catch (e) {
      _closeExportProgress();
      _showSnack(trf('Не удалось сконвертировать: {0}', [e]), isError: true);
    }
  }

  /// Если у видео есть сохранённый диапазон повтора по умолчанию —
  /// спрашивает, экспортировать целиком или только этот диапазон (например,
  /// без заставки). Возвращает:
  ///   null       — диапазона нет вообще, диалог не показывался, продолжаем
  ///                как обычно (целиком);
  ///   'full'     — диалог показан, явно выбрали "Целиком";
  ///   'cancelled'— диалог показан, но закрыли без выбора — экспорт нужно
  ///                прервать совсем, а не тихо продолжить как "целиком";
  ///   RepeatRange— выбрали "Только диапазон", обрезать по нему.
  Future<Object?> _pickExportRange(Video video) async {
    if (video.id == null) return null;
    final range = await _db.getDefaultRange(video.id!);
    if (range == null) return null;

    final choice = await showDialog<Object>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text(tr('Что сохранить?')),
        content: Text(trf('У этого видео есть сохранённый диапазон ({0}) — например, чтобы пропустить заставку.', [range.rangeLabel])),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, 'cancelled'),
            child: Text(tr('Отмена')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, 'full'),
            child: Text(tr('Целиком')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, range),
            child: Text(tr('Только диапазон')),
          ),
        ],
      ),
    );
    // Закрытие свайпом/системной кнопкой "назад" тоже должно считаться
    // отменой, а не тихим "целиком" — showDialog в этом случае вернёт null.
    return choice ?? 'cancelled';
  }

  bool _exportDialogOpen = false;

  void _showExportProgress(String text) {
    _exportDialogOpen = true;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        content: Row(children: [
          const CircularProgressIndicator(),
          const SizedBox(width: 16),
          Expanded(child: Text(text)),
        ]),
      ),
    );
  }

  void _closeExportProgress() {
    if (_exportDialogOpen && mounted) {
      Navigator.of(context, rootNavigator: true).pop();
      _exportDialogOpen = false;
    }
  }

  void _showSnack(String text, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(text),
      backgroundColor: isError ? Colors.redAccent : null,
    ));
  }

  /// Главы видео: тап — перейти, значок справа — повторять главу по кругу
  /// или сохранить её как диапазон повтора.
  void _showChaptersSheet() {
    final video = _mgr.currentVideo;
    final chapters = video?.chapterList ?? const <VideoChapter>[];
    if (video == null || chapters.isEmpty) return;
    String stamp(double seconds) => _fmt(Duration(seconds: seconds.round()));
    showSafeModalBottomSheet(
      context: context,
      builder: (sheetCtx) => Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(
          padding: EdgeInsets.all(16),
          child: Text(tr('Главы'), style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        ),
        for (final c in chapters)
          ListTile(
            title: Text(c.title.isEmpty ? tr('Без названия') : c.title,
                maxLines: 2, overflow: TextOverflow.ellipsis),
            subtitle: Text('${stamp(c.start)} — ${stamp(c.end)}',
                style: const TextStyle(fontSize: 11)),
            onTap: () {
              Navigator.pop(sheetCtx);
              _mgr.seekTo(Duration(milliseconds: (c.start * 1000).round()));
            },
            trailing: PopupMenuButton<String>(
              icon: const Icon(Icons.repeat),
              tooltip: tr('Повтор главы'),
              onSelected: (action) async {
                final start = Duration(milliseconds: (c.start * 1000).round());
                final end = Duration(milliseconds: (c.end * 1000).round());
                if (action == 'loop') {
                  _mgr.setAdhocRange(start, end);
                  await _mgr.seekTo(start);
                  if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                } else if (action == 'save' && video.id != null) {
                  await AppDatabase().createRange(RepeatRange(
                    videoId: video.id!,
                    label: c.title.isEmpty ? tr('Глава') : c.title,
                    startMs: start.inMilliseconds,
                    endMs: end.inMilliseconds,
                  ));
                  await _loadRanges();
                  _showSnack(trf('Диапазон «{0}» сохранён', [c.title]));
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(value: 'loop', child: Text(tr('Повторять эту главу'))),
                PopupMenuItem(value: 'save', child: Text(tr('Сохранить как диапазон'))),
              ],
            ),
          ),
      ]),
    );
  }

  void _showOptions() {
    showSafeModalBottomSheet(
      context: context,
      builder: (_) => Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(padding: const EdgeInsets.all(16),
            child: Text(_mgr.currentVideo?.title ?? '', maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.bold))),
        if (_pipSupported)
          ListTile(
            leading: const Icon(Icons.system_update_alt),
            title: Text(tr('Системный Picture-in-Picture')),
            onTap: () { Navigator.pop(context); _enterPipManually(); },
          ),
        ListTile(
          leading: const Icon(Icons.headphones),
          title: Text(tr('Свернуть, звук в фоне')),
          subtitle: Text(tr('Работает даже при полном закрытии приложения'),
              style: TextStyle(fontSize: 11)),
          onTap: () { Navigator.pop(context); _enableBackgroundAudio(); },
        ),
        if ((_mgr.currentVideo?.chapterList ?? const <VideoChapter>[]).isNotEmpty)
          ListTile(
            leading: const Icon(Icons.bookmarks_outlined),
            title: Text(trf('Главы: {0}', [_mgr.currentVideo!.chapterList.length])),
            subtitle: Text(tr('Перейти к главе или повторять её'),
                style: TextStyle(fontSize: 11)),
            onTap: () { Navigator.pop(context); _showChaptersSheet(); },
          ),
        ListTile(
          leading: const Icon(Icons.content_cut),
          title: Text(_mgr.skips.isEmpty
              ? tr('Пропуски (реклама)')
              : trf('Пропуски: {0}', [_mgr.skips.length])),
          subtitle: Text(tr('Участки, которые плеер проматывает сам'),
              style: TextStyle(fontSize: 11)),
          onTap: () { Navigator.pop(context); _showSkipsSheet(); },
        ),
        ListTile(
          leading: Icon(_mgr.sleepTimerRemaining != null
              ? Icons.bedtime : Icons.bedtime_outlined),
          title: Text(_mgr.sleepTimerRemaining != null
              ? trf('Таймер сна: {0}', [_fmt(_mgr.sleepTimerRemaining!)])
              : tr('Таймер сна')),
          subtitle: Text(tr('Поставит на паузу по истечении времени'),
              style: TextStyle(fontSize: 11)),
          onTap: () { Navigator.pop(context); _showSleepTimerPicker(); },
        ),
        ListTile(
          leading: const Icon(Icons.folder_outlined),
          title: Text(tr('Альбомы')),
          subtitle: Text(tr('Можно выбрать несколько'), style: TextStyle(fontSize: 11)),
          onTap: () { Navigator.pop(context); _moveToAlbum(); },
        ),
        ListTile(
          leading: const Icon(Icons.edit_outlined),
          title: Text(tr('Переименовать / обложка')),
          onTap: () {
            Navigator.pop(context);
            final video = _mgr.currentVideo;
            if (video != null) {
              showVideoActionsSheet(context, video,
                  onChanged: () => setState(() {}), allowDelete: false);
            }
          },
        ),
        ListTile(
          leading: const Icon(Icons.download_outlined),
          title: Text(tr('Экспортировать')),
          subtitle: Text(tr('В галерею, на устройство, или в MP3'),
              style: TextStyle(fontSize: 11)),
          onTap: () { Navigator.pop(context); _showExportOptions(); },
        ),
        ListTile(
          leading: const Icon(Icons.info_outline),
          title: Text(tr('Video info')),
          onTap: () { Navigator.pop(context); _showInfo(); },
        ),
        ListTile(
          leading: const Icon(Icons.delete_outline, color: Colors.redAccent),
          title: Text(tr('Delete video'), style: TextStyle(color: Colors.redAccent)),
          onTap: () { Navigator.pop(context); _deleteVideo(); },
        ),
      ]),
    );
  }

  void _moveToAlbum() async {
    final video = _mgr.currentVideo;
    if (!mounted || video == null) return;
    await showVideoAlbumsDialog(context, video);
  }

  void _showInfo() {
    final v = _mgr.currentVideo;
    if (v == null) return;
    showDialog(context: context, builder: (_) => AlertDialog(
      backgroundColor: const Color(0xFF16161E),
      title: Text(tr('Video info')),
      content: Column(mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _infoRow('Title', v.title),
          _infoRow('Platform', v.platform ?? 'unknown'),
          _infoRow('Duration', v.durationFormatted.isEmpty ? 'unknown' : v.durationFormatted),
          _infoRow('Size', v.fileSizeFormatted),
          if (v.sourceUrl != null) _infoRow('Source', v.sourceUrl!),
        ],
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
    ));
  }

  Widget _infoRow(String label, String value) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: const TextStyle(color: Colors.white38, fontSize: 11)),
      Text(value, style: const TextStyle(fontSize: 13)),
    ]),
  );

  void _deleteVideo() {
    final video = _mgr.currentVideo;
    if (video == null) return;
    showDialog(context: context, builder: (_) => AlertDialog(
      backgroundColor: const Color(0xFF16161E),
      title: Text(tr('Delete video?')),
      content: Text(tr('This will permanently delete the file.')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
        TextButton(
          onPressed: () async {
            Navigator.pop(context);
            await DownloadService().deleteVideoFile(video.filePath);
            await DownloadService().deleteThumbnail(video.thumbnailPath);
            await _db.deleteVideo(video.id!);
            await _mgr.close();
            if (mounted) Navigator.pop(context);
          },
          child: Text(tr('Delete'), style: TextStyle(color: Colors.redAccent)),
        ),
      ],
    ));
  }

  IconData _volumeIcon() {
    if (_volume <= 0) return Icons.volume_off;
    if (_volume < 0.5) return Icons.volume_down;
    return Icons.volume_up;
  }

  bool _minimizing = false;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) return;
        // Если ушли через кнопку сворачивания — не останавливаем плеер,
        // он уже переведён в мини-режим менеджером. Во всех остальных
        // случаях (обычная стрелка назад, системный жест) — стоп.
        if (!_minimizing) {
          _mgr.close();
        }
      },
      child: _buildContent(context),
    );
  }

  /// Оборачивает [child] (обычно Chewie) в рамку нужной формы. Если видео
  /// вертикальное И для него включена настройка "показывать горизонтально" —
  /// рамка становится 16:9 с чёрными полосами по бокам (сама картинка не
  /// обрезается и не искажается — просто рендерится в своём родном формате
  /// по центру более широкой рамки). Для горизонтальных видео эта настройка
  /// ни на что не влияет — они и так уже в своей естественной форме.
  Widget _videoFrame(VideoPlayerController ctrl, Widget child) {
    final raw = ctrl.value.aspectRatio;
    final isVertical = raw < 1;
    final wantsLetterbox = isVertical && (_mgr.currentVideo?.letterboxLandscape ?? false);
    if (!wantsLetterbox) {
      return AspectRatio(aspectRatio: raw, child: child);
    }
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: ColoredBox(
        color: Colors.black,
        child: Center(child: AspectRatio(aspectRatio: raw, child: child)),
      ),
    );
  }

  /// Соотношение сторон для PiP-окна — то же самое, что и для основного
  /// плеера: если включён горизонтальный просмотр для вертикального видео,
  /// само PiP-окно тоже должно быть широким (16:9), а не узким.
  double _effectivePipAspect() {
    final raw = _mgr.controller?.value.aspectRatio ?? (16 / 9);
    if (raw < 1 && (_mgr.currentVideo?.letterboxLandscape ?? false)) return 16 / 9;
    return raw;
  }

  Widget _buildContent(BuildContext context) {
    // Показываем минимальный UI, если система уже перевела нас в PiP —
    // рекомендация самой документации Android (мелкие виджеты неудобны
    // для тача в маленьком окошке, всё равно есть системные Actions).
    if (_isInPip) {
      final ctrl = _mgr.controller;
      return Scaffold(
        backgroundColor: Colors.black,
        body: ctrl == null
            ? const SizedBox.shrink()
            : Center(child: _videoFrame(ctrl, Chewie(controller: _mgr.chewieController!))),
      );
    }

    final video = _mgr.currentVideo;
    final hasNext = _mgr.hasNext;

    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(children: [
          // Title bar
          Row(children: [
            IconButton(icon: const Icon(Icons.arrow_back), color: Colors.white,
                onPressed: () => Navigator.of(context).pop()),
            Expanded(child: Text(video?.title ?? '', maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 14))),
            IconButton(
              icon: Icon(_volumeIcon()), color: Colors.white,
              tooltip: tr('Volume'),
              onPressed: () => setState(() => _showVolumeSlider = !_showVolumeSlider),
            ),
            IconButton(
              icon: Icon(Icons.repeat, color: _mgr.isLoopActive ? const Color(0xFF7C5CFC) : Colors.white),
              tooltip: tr('Repeat ranges'),
              onPressed: _openRangeManagerSheet,
            ),
            IconButton(
              icon: const Icon(Icons.picture_in_picture_alt),
              color: Colors.white,
              tooltip: tr('Свернуть в мини-окно (внутри приложения)'),
              onPressed: _minimizeInApp,
            ),
            IconButton(icon: const Icon(Icons.more_vert), color: Colors.white,
                onPressed: _showOptions),
          ]),

          // Индикатор активного диапазона
          if (_mgr.isLoopActive)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Row(children: [
                const Icon(Icons.repeat, size: 14, color: Color(0xFF7C5CFC)),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _mgr.activeRange != null
                        ? '${_mgr.activeRange!.label}: ${_mgr.activeRange!.rangeLabel}'
                        : trf('Повтор: {0} — {1}', [_fmt(_mgr.effectiveStart), _fmt(_mgr.effectiveEnd)]),
                    style: const TextStyle(color: Colors.white54, fontSize: 12),
                  ),
                ),
                TextButton(
                  onPressed: _openRangeManagerSheet,
                  child: Text(tr('Диапазоны'), style: TextStyle(fontSize: 12)),
                ),
              ]),
            ),

          // Панель разметки пропуска: начало уже отмечено, ищем конец.
          if (_mgr.pendingSkipStart != null)
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E2A),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFF7C5CFC)),
              ),
              child: Row(children: [
                const Icon(Icons.content_cut, size: 16, color: Color(0xFF7C5CFC)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(trf('Пропуск с {0} — найдите конец', [_fmt(_mgr.pendingSkipStart!)]),
                      style: const TextStyle(color: Colors.white70, fontSize: 12)),
                ),
                TextButton(
                  onPressed: _finishMarkingSkip,
                  child: Text(tr('Конец здесь'), style: TextStyle(fontSize: 12)),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close, size: 18, color: Colors.white54),
                  onPressed: _mgr.cancelMarkingSkip,
                ),
              ]),
            ),

          // Индикатор пропусков (если они есть у этого видео)
          if (_mgr.skips.isNotEmpty && _mgr.pendingSkipStart == null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: InkWell(
                onTap: _showSkipsSheet,
                child: Row(children: [
                  Icon(Icons.content_cut, size: 14,
                      color: _mgr.skipsEnabled ? const Color(0xFF7C5CFC) : Colors.white24),
                  const SizedBox(width: 6),
                  Text(
                    _mgr.skipsEnabled
                        ? trf('Пропусков: {0}', [_mgr.skips.length])
                        : trf('Пропуски выключены ({0})', [_mgr.skips.length]),
                    style: const TextStyle(color: Colors.white54, fontSize: 12),
                  ),
                ]),
              ),
            ),

          // Видимый отсчёт таймера сна — виден постоянно, пока активен, не
          // только в тексте пункта меню (туда ещё нужно было зайти, чтобы
          // увидеть). Тап — сразу к пикеру, чтобы быстро поменять/отключить.
          if (_mgr.sleepTimerRemaining != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: InkWell(
                onTap: _showSleepTimerPicker,
                child: Row(children: [
                  const Icon(Icons.bedtime, size: 14, color: Color(0xFF7C5CFC)),
                  const SizedBox(width: 6),
                  Text(trf('Таймер сна: {0}', [_fmt(_mgr.sleepTimerRemaining!)]),
                      style: const TextStyle(color: Colors.white54, fontSize: 12)),
                ]),
              ),
            ),

          // Слайдер громкости
          if (_showVolumeSlider)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(children: [
                Icon(_volumeIcon(), color: Colors.white54, size: 18),
                Expanded(
                  child: SliderTheme(
                    data: SliderThemeData(
                      activeTrackColor: const Color(0xFF7C5CFC),
                      inactiveTrackColor: const Color(0xFF2A2A38),
                      thumbColor: const Color(0xFF7C5CFC),
                      overlayColor: const Color(0x337C5CFC),
                      trackHeight: 3,
                    ),
                    child: Slider(
                      value: _volume, min: 0, max: 1,
                      onChanged: (v) {
                        setState(() => _mgr.setVolume(v));
                      },
                    ),
                  ),
                ),
                SizedBox(width: 32, child: Text('${(_volume * 100).round()}%',
                    style: const TextStyle(color: Colors.white54, fontSize: 11))),
              ]),
            ),

          // Player
          Expanded(child: _mgr.hasError
            ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.error_outline, size: 64, color: Colors.white38),
                SizedBox(height: 16),
                Text(tr('Video file not found'), style: TextStyle(color: Colors.white54)),
              ]))
            : (_mgr.chewieController == null || _mgr.isLoading || _mgr.controller == null)
              ? const Center(child: CircularProgressIndicator())
              : Center(child: _videoFrame(_mgr.controller!, Chewie(controller: _mgr.chewieController!))),
          ),

          if (hasNext && !_mgr.isLoading)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(children: [
                Expanded(
                  child: Text(
                    trf('Далее: {0}', [_mgr.playlist![_mgr.currentIndex + 1].title]),
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white38, fontSize: 12),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.skip_next, color: Colors.white70),
                  onPressed: _mgr.playNext,
                  tooltip: tr('Следующее видео'),
                ),
              ]),
            ),
        ]),
      ),
    );
  }

  @override
  void dispose() {
    _mgr.removeListener(_onManagerChanged);
    PipService.instance.removeListener(_onPipModeChanged);
    // Колбэки действий (Play/Pause/Next/+10s/Stop) НЕ сбрасываем — они
    // постоянные, живут в PlaybackManager весь жизненный цикл приложения.
    if (_pipSupported && !_mgr.isBackgroundAudio) PipService.instance.setAutoEnter(false);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    // ВАЖНО: контроллер НЕ уничтожаем здесь — если пользователь свернул
    // видео в мини-плеер или включил фоновый звук, воспроизведение должно
    // продолжаться. Он будет закрыт явно через _mgr.close().
    super.dispose();
  }
}
