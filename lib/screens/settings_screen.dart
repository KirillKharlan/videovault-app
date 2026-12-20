import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import '../screens/storage_screen.dart';
import '../services/backup_service.dart';
import '../services/download_manager.dart';
import '../services/pip_service.dart';
import '../services/local_ytdlp_service.dart';
import '../widgets/safe_bottom_sheet.dart';
import '../services/settings_service.dart';
import '../services/update_service.dart';
import '../i18n/i18n.dart';

/// Вкладка "Настройки" — сюда добавляем прочие настройки приложения по
/// мере необходимости (сейчас — режим воспроизведения и способ скачивания).
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final purple = Theme.of(context).colorScheme.primary;
    return Scaffold(
      body: SafeArea(
        child: ListenableBuilder(
          listenable: SettingsService.instance,
          builder: (context, _) {
            final settings = SettingsService.instance;
            return ListView(
              padding: const EdgeInsets.all(20),
              children: [
                Text(tr('Настройки'),
                    style: TextStyle(fontSize: 26, fontWeight: FontWeight.bold, color: purple)),
                const SizedBox(height: 24),

                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Theme.of(context).cardColor,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(tr('Режим воспроизведения'),
                        style: TextStyle(color: Colors.white54, fontSize: 12)),
                    const SizedBox(height: 12),
                    _ModeOption(
                      icon: Icons.movie_outlined,
                      title: tr('Видео'),
                      subtitle: tr('Запоминает место, где остановились, и предлагает '
                          'продолжить оттуда или с сохранённого диапазона'),
                      selected: settings.mode == PlaybackMode.video,
                      onTap: () => settings.setMode(PlaybackMode.video),
                    ),
                    const Divider(color: Color(0xFF2A2A38), height: 24),
                    _ModeOption(
                      icon: Icons.music_note_outlined,
                      title: tr('Музыка'),
                      subtitle: tr('Не запоминает и не предлагает продолжить с места '
                          'остановки — каждое воспроизведение начинается заново '
                          '(диапазоны повтора по-прежнему работают)'),
                      selected: settings.mode == PlaybackMode.music,
                      onTap: () => settings.setMode(PlaybackMode.music),
                    ),
                  ]),
                ),

                const SizedBox(height: 16),
                const _BackgroundPlaybackCard(),

                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Theme.of(context).cardColor,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Text('yt-dlp',
                        style: TextStyle(color: Colors.white54, fontSize: 12)),
                    const SizedBox(height: 4),
                    Text(
                      tr('Видео скачиваются прямо на телефоне встроенным yt-dlp. Он сам '
                      'обновляется при каждом входе в приложение; здесь можно проверить '
                      'его работу и обновить вручную. Во время скачивания держите '
                      'приложение открытым.'),
                      style: TextStyle(color: Colors.white38, fontSize: 12),
                    ),
                    const SizedBox(height: 12),
                    const _LocalYtdlpCheck(),
                  ]),
                ),

                const SizedBox(height: 16),
                const _LanguageCard(),
                const SizedBox(height: 16),
                const _StorageCard(),
                const SizedBox(height: 16),
                const _BackupCard(),
                const SizedBox(height: 16),
                const _DownloadSettingsCard(),
                const SizedBox(height: 16),
                const _UpdateCard(),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Что делать после «Свернуть, звук в фоне» в плеере.
class _BackgroundPlaybackCard extends StatelessWidget {
  const _BackgroundPlaybackCard();

  @override
  Widget build(BuildContext context) {
    final settings = SettingsService.instance;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(16),
      ),
      child: ListenableBuilder(
        listenable: settings,
        builder: (context, _) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(tr('Звук в фоне'), style: TextStyle(color: Colors.white54, fontSize: 12)),
          const SizedBox(height: 8),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            secondary: const Icon(Icons.exit_to_app, color: Colors.white54),
            title: Text(tr('Сворачивать приложение сразу')),
            subtitle: Text(
              tr('После «Свернуть, звук в фоне» приложение уходит на рабочий стол. '
              'Если выключено — закрывается только плеер, а вы остаётесь в приложении'),
              style: TextStyle(fontSize: 12),
            ),
            value: settings.backgroundLeavesApp,
            onChanged: settings.setBackgroundLeavesApp,
          ),
        ]),
      ),
    );
  }
}

class _ModeOption extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  const _ModeOption({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final purple = Theme.of(context).colorScheme.primary;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, color: selected ? purple : Colors.white38),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title,
                  style: TextStyle(
                      color: selected ? Colors.white : Colors.white70,
                      fontWeight: FontWeight.w600, fontSize: 15)),
              const SizedBox(height: 2),
              Text(subtitle, style: const TextStyle(color: Colors.white38, fontSize: 12)),
            ]),
          ),
          const SizedBox(width: 8),
          Icon(selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
              color: selected ? purple : Colors.white24),
        ]),
      ),
    );
  }
}

/// Диагностика: запускает yt-dlp внутри приложения и показывает его версию
/// либо текст ошибки (первый запуск распаковывает Python и ffmpeg).
class _LocalYtdlpCheck extends StatefulWidget {
  const _LocalYtdlpCheck();

  @override
  State<_LocalYtdlpCheck> createState() => _LocalYtdlpCheckState();
}

class _LocalYtdlpCheckState extends State<_LocalYtdlpCheck> {
  bool _busy = false;
  bool _ok = false;
  String? _result;

  Future<void> _update() async {
    setState(() { _busy = true; _result = null; });
    try {
      final r = await LocalYtdlpService.instance.update();
      if (!mounted) return;
      final changed = r.changed ? trf('обновлён: {0} → {1}', [r.before, r.after]) : trf('версия {0} (без изменений)', [r.after]);
      setState(() { _busy = false; _ok = true; _result = 'yt-dlp $changed\n${r.detail}'; });
    } catch (e) {
      if (!mounted) return;
      setState(() { _busy = false; _ok = false; _result = trf('Не удалось обновить: {0}', [e]); });
    }
  }

  Future<void> _check() async {
    setState(() { _busy = true; _result = null; });
    try {
      final v = await LocalYtdlpService.instance.version();
      if (!mounted) return;
      setState(() { _busy = false; _ok = true; _result = trf('yt-dlp на телефоне работает, версия {0}', [v]); });
    } catch (e) {
      if (!mounted) return;
      setState(() { _busy = false; _ok = false; _result = trf('Не запустился: {0}', [e]); });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      OutlinedButton.icon(
        onPressed: _busy ? null : _check,
        icon: _busy
            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.health_and_safety_outlined, size: 18),
        label: Text(_busy ? tr('Подождите… (первый раз может занять до минуты)')
                          : tr('Проверить yt-dlp на телефоне')),
      ),
      const SizedBox(height: 8),
      OutlinedButton.icon(
        onPressed: _busy ? null : _update,
        icon: const Icon(Icons.system_update_alt, size: 18),
        label: Text(tr('Обновить yt-dlp до последней версии')),
      ),
      if (_result != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: SelectableText(_result!,
              style: TextStyle(color: _ok ? Colors.greenAccent : Colors.redAccent, fontSize: 12)),
        ),
    ]);
  }
}

/// Обновление приложения: проверка последнего релиза GitHub, скачивание APK
/// и запуск установки (см. services/update_service.dart).
class _UpdateCard extends StatelessWidget {
  const _UpdateCard();

  static String _mb(int bytes) => trf('{0} МБ', [(bytes / 1024 / 1024).toStringAsFixed(1)]);

  @override
  Widget build(BuildContext context) {
    final updates = UpdateService.instance;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(16),
      ),
      child: ListenableBuilder(
        listenable: updates,
        builder: (context, _) {
          final info = updates.available;
          final status = updates.status;
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr('Обновление приложения'),
                style: TextStyle(color: Colors.white54, fontSize: 12)),
            const SizedBox(height: 12),
            Text(
              UpdateService.enabled
                  ? trf('Установлена сборка #{0}', [UpdateService.currentBuild])
                  : tr('Проверка обновлений работает только в сборках из GitHub Actions'),
              style: const TextStyle(fontSize: 15),
            ),
            if (UpdateService.enabled) ...[
              const SizedBox(height: 12),
              if (status == UpdateStatus.upToDate)
                Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: Text(tr('У вас последняя сборка'),
                      style: TextStyle(color: Colors.greenAccent, fontSize: 13)),
                ),
              if (status == UpdateStatus.error && updates.error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: SelectableText(updates.error!,
                      style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
                ),
              if (info != null && status != UpdateStatus.upToDate) ...[
                Text(trf('Доступна сборка #{0}{1}', [info.build, info.size > 0 ? ' · ${_mb(info.size)}' : '']),
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                if (info.notes.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4, bottom: 8),
                    child: Text(info.notes,
                        maxLines: 4,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white54, fontSize: 12)),
                  ),
              ],
              if (status == UpdateStatus.downloading) ...[
                LinearProgressIndicator(value: updates.progress > 0 ? updates.progress : null),
                const SizedBox(height: 6),
                Text(trf('Скачивание… {0}%', [(updates.progress * 100).toStringAsFixed(0)]),
                    style: const TextStyle(color: Colors.white54, fontSize: 12)),
              ] else if (status == UpdateStatus.needsPermission) ...[
                Text(tr('Разрешите этому приложению установку обновлений в открывшихся '
                    'настройках, вернитесь сюда и нажмите «Установить».'),
                    style: TextStyle(color: Colors.amberAccent, fontSize: 12)),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: updates.install,
                  icon: const Icon(Icons.system_update, size: 18),
                  label: Text(tr('Установить')),
                ),
              ] else if (status == UpdateStatus.readyToInstall) ...[
                Text(tr('Установка запущена. Если окно не появилось — нажмите кнопку ещё раз.'),
                    style: TextStyle(color: Colors.white54, fontSize: 12)),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: updates.install,
                  icon: const Icon(Icons.system_update, size: 18),
                  label: Text(tr('Установить')),
                ),
              ] else if (status == UpdateStatus.available || (info != null && status == UpdateStatus.error)) ...[
                FilledButton.icon(
                  onPressed: updates.downloadAndInstall,
                  icon: const Icon(Icons.download, size: 18),
                  label: Text(tr('Скачать и установить')),
                ),
              ] else ...[
                OutlinedButton.icon(
                  onPressed: status == UpdateStatus.checking ? null : updates.check,
                  icon: status == UpdateStatus.checking
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.refresh, size: 18),
                  label: Text(status == UpdateStatus.checking ? tr('Проверка…') : tr('Проверить обновления')),
                ),
              ],
            ],
          ]);
        },
      ),
    );
  }
}

/// Настройки загрузки: качество по умолчанию и автопропуск рекламы.
class _DownloadSettingsCard extends StatelessWidget {
  const _DownloadSettingsCard();

  static const _presets = ['best', '2160', '1440', '1080', '720', '480', '360', '240'];

  static String _label(String? q) {
    if (q == null) return tr('Спрашивать каждый раз');
    if (q == 'best') return tr('Лучшее доступное');
    return '${q}p';
  }

  void _pickQuality(BuildContext context) {
    final settings = SettingsService.instance;
    showSafeModalBottomSheet(
      context: context,
      builder: (sheetCtx) => Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(
          padding: EdgeInsets.all(16),
          child: Text(tr('Качество по умолчанию'),
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        ),
        for (final q in <String?>[null, ..._presets])
          ListTile(
            title: Text(_label(q)),
            subtitle: q == null
                ? Text(tr('Окно выбора показывается при каждой загрузке'))
                : null,
            trailing: settings.defaultQuality == q
                ? Icon(Icons.check, color: Theme.of(sheetCtx).colorScheme.primary)
                : null,
            onTap: () {
              settings.setDefaultQuality(q);
              Navigator.pop(sheetCtx);
            },
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Text(
            tr('Если такого качества у видео нет, появится обычное окно выбора '
            'с пояснением.'),
            style: TextStyle(color: Colors.white38, fontSize: 12),
          ),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = SettingsService.instance;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(16),
      ),
      child: ListenableBuilder(
        listenable: settings,
        builder: (context, _) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(tr('Загрузка'), style: TextStyle(color: Colors.white54, fontSize: 12)),
          const SizedBox(height: 8),
          InkWell(
            onTap: () => _pickQuality(context),
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(children: [
                const Icon(Icons.hd_outlined, color: Colors.white54),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(tr('Качество по умолчанию')),
                    Text(_label(settings.defaultQuality),
                        style: const TextStyle(color: Colors.white54, fontSize: 12)),
                  ]),
                ),
                const Icon(Icons.chevron_right, color: Colors.white38),
              ]),
            ),
          ),
          const Divider(color: Color(0xFF2A2A38), height: 16),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            secondary: const Icon(Icons.fast_forward_outlined, color: Colors.white54),
            title: Text(tr('Автопропуск рекламы')),
            subtitle: Text(
              tr('Видео с YouTube: после скачивания пропуски для спонсорских вставок '
              'и самопиара добавляются сами (SponsorBlock)'),
              style: TextStyle(fontSize: 12),
            ),
            value: settings.sponsorBlock,
            onChanged: settings.setSponsorBlock,
          ),
        ]),
      ),
    );
  }
}

/// Переход на экран «Занятое место».
class _StorageCard extends StatelessWidget {
  const _StorageCard();

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Theme.of(context).cardColor,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => Navigator.push(
            context, MaterialPageRoute(builder: (_) => const StorageScreen())),
        child: Padding(
          padding: EdgeInsets.all(16),
          child: Row(children: [
            Icon(Icons.storage_outlined, color: Colors.white54),
            SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(tr('Занятое место')),
                Text(tr('Что занимает место и как освободить'),
                    style: TextStyle(color: Colors.white54, fontSize: 12)),
              ]),
            ),
            Icon(Icons.chevron_right, color: Colors.white38),
          ]),
        ),
      ),
    );
  }
}

/// Резервная копия библиотеки (альбомы, порядок, диапазоны, пропуски, настройки).
/// Видеофайлы в копию не входят — они восстанавливаются повторным скачиванием.
class _BackupCard extends StatefulWidget {
  const _BackupCard();

  @override
  State<_BackupCard> createState() => _BackupCardState();
}

class _BackupCardState extends State<_BackupCard> {
  bool _busy = false;

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _create() async {
    setState(() => _busy = true);
    BackupCreated created;
    try {
      created = await BackupService.instance.createBackupFile();
    } catch (e) {
      if (mounted) setState(() => _busy = false);
      _snack(trf('Не удалось создать копию: {0}', [e]));
      return;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    final name = created.path.split('/').last;
    showSafeModalBottomSheet(
      context: context,
      builder: (sheetCtx) => Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Text(trf('Копия готова: {0} видео, {1} альбомов', [created.videos, created.albums]),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(
            trf('Видеофайлы в копию не входят — хранятся ссылки и ваши настройки.{0}', [created.skippedNoUrl > 0 ? trf(' Не вошло видео без ссылки (импорт из галереи): {0}.', [created.skippedNoUrl]) : '']),
            style: const TextStyle(color: Colors.white54, fontSize: 12),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.save_alt),
          title: Text(tr('Сохранить в файл')),
          onTap: () async {
            Navigator.pop(sheetCtx);
            try {
              final saved = await PipService.instance.saveFileWithPicker(
                sourcePath: created.path,
                suggestedName: name,
                mimeType: 'application/json',
              );
              if (saved) _snack(tr('Копия сохранена'));
            } catch (e) {
              _snack(trf('Не удалось сохранить: {0}', [e]));
            }
          },
        ),
        ListTile(
          leading: const Icon(Icons.share),
          title: Text(tr('Поделиться')),
          subtitle: Text(tr('Отправить себе в облако или мессенджер'), style: TextStyle(fontSize: 11)),
          onTap: () async {
            Navigator.pop(sheetCtx);
            try {
              await SharePlus.instance.share(ShareParams(files: [XFile(created.path)], text: name));
            } catch (e) {
              _snack(trf('Не удалось поделиться: {0}', [e]));
            }
          },
        ),
      ]),
    );
  }

  Future<void> _restore() async {
    final String? path;
    try {
      path = await PipService.instance.openFileWithPicker();
    } catch (e) {
      _snack(trf('Не удалось выбрать файл: {0}', [e]));
      return;
    }
    if (path == null || !mounted) return;

    setState(() => _busy = true);
    BackupPreview preview;
    try {
      preview = await BackupService.instance.preview(path);
    } catch (e) {
      if (mounted) setState(() => _busy = false);
      _snack('$e'.replaceFirst('Exception: ', ''));
      return;
    }
    if (!mounted) return;
    setState(() => _busy = false);

    var redownload = preview.missing.isNotEmpty;
    final total = preview.existing.length + preview.missing.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          backgroundColor: const Color(0xFF16161E),
          title: Text(tr('Восстановить из копии')),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(trf('В копии: {0} видео, {1} альбомов.', [total, preview.albumCount])),
              const SizedBox(height: 8),
              Text(trf('Уже есть на этом телефоне: {0}. Для них вернутся альбомы, порядок, диапазоны повтора и пропуски.', [preview.existing.length]),
                  style: const TextStyle(color: Colors.white70, fontSize: 13)),
              if (preview.missing.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(trf('Нет на телефоне: {0}. Файлы в копии не хранятся — их можно скачать заново.', [preview.missing.length]),
                    style: const TextStyle(color: Colors.white70, fontSize: 13)),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: redownload,
                  onChanged: (v) => setLocal(() => redownload = v ?? false),
                  title: Text(trf('Скачать заново ({0})', [preview.missing.length]),
                      style: const TextStyle(fontSize: 14)),
                  subtitle: Text(tr('Качество — по умолчанию из настроек или лучшее'),
                      style: TextStyle(fontSize: 11)),
                ),
              ],
              const SizedBox(height: 4),
              Text(tr('Также вернутся настройки приложения из копии.'),
                  style: TextStyle(color: Colors.white38, fontSize: 12)),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogCtx, false), child: Text(tr('Отмена'))),
            TextButton(onPressed: () => Navigator.pop(dialogCtx, true), child: Text(tr('Восстановить'))),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _busy = true);
    try {
      final r = await BackupService.instance.restore(preview, redownloadMissing: redownload);
      _snack(trf('Восстановлено: {0} видео{1}{2}{3}', [r.appliedToExisting, r.albumsCreated > 0 ? trf(', новых альбомов: {0}', [r.albumsCreated]) : '', r.queuedDownloads > 0 ? trf(', в очереди скачивания: {0}', [r.queuedDownloads]) : '', r.skipped > 0 ? trf(', пропущено записей: {0}', [r.skipped]) : '']));
    } catch (e) {
      _snack(trf('Не удалось восстановить: {0}', [e]));
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(tr('Резервная копия'), style: TextStyle(color: Colors.white54, fontSize: 12)),
        const SizedBox(height: 4),
        Text(
          tr('Альбомы, порядок видео, диапазоны повтора, пропуски и настройки. '
          'Сами видеофайлы в копию не входят — после переустановки их можно скачать заново.'),
          style: TextStyle(color: Colors.white38, fontSize: 12),
        ),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          OutlinedButton.icon(
            onPressed: _busy ? null : _create,
            icon: _busy
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.backup_outlined, size: 18),
            label: Text(tr('Создать копию')),
          ),
          OutlinedButton.icon(
            onPressed: _busy ? null : _restore,
            icon: const Icon(Icons.restore, size: 18),
            label: Text(tr('Восстановить')),
          ),
        ]),
        ListenableBuilder(
          listenable: RestoreReport.instance,
          builder: (context, _) {
            final r = RestoreReport.instance;
            if (r.items.isEmpty) return const SizedBox.shrink();
            final problems = r.problems.length;
            return Padding(
              padding: const EdgeInsets.only(top: 12),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: _showReport,
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.white10,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(children: [
                    Icon(problems > 0 ? Icons.warning_amber_rounded : Icons.download_done,
                        color: problems > 0 ? Colors.orangeAccent : Colors.greenAccent),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        trf('Скачано после восстановления: {0} из {1}', [r.done, r.items.length]) +
                            (problems > 0
                                ? '\n${trf('Не скачалось: {0} — нажмите, чтобы посмотреть', [problems])}'
                                : ''),
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                    const Icon(Icons.chevron_right, color: Colors.white38),
                  ]),
                ),
              ),
            );
          },
        ),
      ]),
    );
  }

  /// Что не скачалось при восстановлении: название, автор и причина; можно повторить
  /// или скопировать список (например, чтобы поискать эти видео в другом месте).
  Future<void> _showReport() async {
    final report = RestoreReport.instance;
    report.refreshStale({for (final j in DownloadManager.instance.jobs) j.url});
    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => ListenableBuilder(
        listenable: report,
        builder: (ctx, _) {
          final problems = report.problems;
          String reasonOf(RestoreItem i) => i.status == RestoreItemStatus.interrupted
              ? tr('Прервано: приложение было закрыто до конца скачивания')
              : (i.error ?? tr('Неизвестная ошибка'));
          return AlertDialog(
            backgroundColor: const Color(0xFF16161E),
            title: Text(tr('Восстановление: скачивание')),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(trf('Скачано: {0} из {1}', [report.done, report.items.length])),
                if (report.pending > 0)
                  Text(trf('Ещё скачивается: {0}', [report.pending]),
                      style: const TextStyle(color: Colors.white70, fontSize: 13)),
                if (problems.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(trf('Не скачалось: {0}', [problems.length]),
                      style: const TextStyle(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 4),
                  Flexible(
                    child: ListView(shrinkWrap: true, children: [
                      for (final p in problems)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(p.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                            [if (p.uploader != null) p.uploader!, reasonOf(p)].join('\n'),
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                    ]),
                  ),
                ],
              ]),
            ),
            actions: [
              if (problems.isNotEmpty)
                TextButton(
                  onPressed: () async {
                    final text = problems
                        .map((p) => '${p.title}${p.uploader != null ? ' — ${p.uploader}' : ''}\n${p.url}\n${reasonOf(p)}')
                        .join('\n\n');
                    await Clipboard.setData(ClipboardData(text: text));
                    _snack(tr('Список скопирован'));
                  },
                  child: Text(tr('Скопировать список')),
                ),
              if (problems.isNotEmpty)
                TextButton(
                  onPressed: () async {
                    final n = await BackupService.instance.resumeRestore();
                    _snack(trf('В очереди скачивания: {0}', [n]));
                  },
                  child: Text(trf('Повторить ({0})', [problems.length])),
                ),
              if (report.pending == 0)
                TextButton(
                  onPressed: () {
                    report.clear();
                    Navigator.pop(dialogCtx);
                  },
                  child: Text(tr('Очистить отчёт')),
                ),
              TextButton(onPressed: () => Navigator.pop(dialogCtx), child: Text(tr('Закрыть'))),
            ],
          );
        },
      ),
    );
  }
}

/// Язык интерфейса. Названия языков и заголовок не переводятся — человек должен
/// найти нужный язык, даже если сейчас выбран непонятный ему.
class _LanguageCard extends StatelessWidget {
  const _LanguageCard();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Язык / Language / Мова',
            style: TextStyle(color: Colors.white54, fontSize: 12)),
        const SizedBox(height: 4),
        for (final entry in I18n.languages.entries)
          _ModeOption(
            icon: Icons.language,
            title: entry.value,
            subtitle: '',
            selected: I18n.lang == entry.key,
            onTap: () => I18n.setLanguage(entry.key),
          ),
      ]),
    );
  }
}
