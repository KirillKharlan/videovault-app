import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import '../i18n/i18n.dart';
import '../models/database.dart';
import '../models/video_info.dart';
import '../services/download_manager.dart';
import '../services/local_ytdlp_service.dart';
import '../services/settings_service.dart';
import '../services/url_utils.dart';
import '../widgets/safe_bottom_sheet.dart';

/// Встроенный YouTube: листаете как в обычном браузере, а когда открыто видео, внизу
/// появляется кнопка «Скачать». Она копирует чистую ссылку на видео в буфер обмена и
/// предлагает выбрать альбом и качество; загрузка идёт через обычную очередь загрузок.
///
/// Ограничения: полноэкранный режим плеера YouTube во встроенном окне не поддерживается, а
/// вход в аккаунт Google (если вы в него вошли) относится только к этому окну — yt-dlp им не
/// пользуется, поэтому закрытые и возрастные видео могут не скачаться.
class YoutubeBrowserScreen extends StatefulWidget {
  const YoutubeBrowserScreen({super.key});

  @override
  State<YoutubeBrowserScreen> createState() => _YoutubeBrowserScreenState();
}

class _DownloadChoice {
  final int? albumId;
  final String? albumName;
  final String quality;
  const _DownloadChoice(this.albumId, this.albumName, this.quality);
}

class _YoutubeBrowserScreenState extends State<YoutubeBrowserScreen> {
  static const _home = 'https://m.youtube.com/';
  // Последний выбор помним, пока приложение открыто: пачку видео удобно качать в один альбом.
  static int? _lastAlbumId;
  static String? _lastAlbumName;
  static String? _lastQuality;

  // Главные кадры открываем только на сайтах Google/YouTube: из рекламы и описаний нельзя
  // «уйти» на посторонний сайт внутри приложения.
  static const _allowedRoots = [
    'youtube.com', 'youtu.be', 'youtube-nocookie.com', 'google.com', 'gstatic.com',
    'googleusercontent.com',
  ];

  final _db = AppDatabase();
  late final WebViewController _web;
  String? _videoUrl; // чистая ссылка на видео, если открыта страница видео
  int _progress = 0;

  @override
  void initState() {
    super.initState();
    _web = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF0F0F0F))
      ..setNavigationDelegate(NavigationDelegate(
        onNavigationRequest: _onNavigationRequest,
        onPageStarted: _onUrl,
        onPageFinished: _onUrl,
        // YouTube — одностраничный сайт: переходы между видео не перезагружают страницу,
        // и новый адрес приходит именно сюда.
        onUrlChange: (change) => _onUrl(change.url),
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
      ))
      ..loadRequest(Uri.parse(_home));
  }

  void _onUrl(String? url) {
    final video = url == null ? null : canonicalYoutubeVideoUrl(url);
    if (video != _videoUrl && mounted) setState(() => _videoUrl = video);
  }

  NavigationDecision _onNavigationRequest(NavigationRequest request) {
    final uri = Uri.tryParse(request.url);
    if (uri == null) return NavigationDecision.prevent;
    if (uri.scheme == 'about') return NavigationDecision.navigate;
    // intent://, vnd.youtube:, market:… — «открыть в приложении» не нужно.
    if (uri.scheme != 'http' && uri.scheme != 'https') return NavigationDecision.prevent;
    if (request.isMainFrame) {
      final host = uri.host.toLowerCase();
      final ok = _allowedRoots.any((r) => host == r || host.endsWith('.$r'));
      if (!ok) {
        _snack(tr('Внешние ссылки здесь не открываются'));
        return NavigationDecision.prevent;
      }
    }
    return NavigationDecision.navigate;
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  static String _cleanTitle(String? raw) {
    final t = (raw ?? '').replaceAll(RegExp(r'\s*-\s*YouTube\s*$'), '').trim();
    return t;
  }

  Future<void> _copyLink() async {
    final url = _videoUrl;
    if (url == null) return;
    await Clipboard.setData(ClipboardData(text: url));
    _snack(tr('Ссылка скопирована'));
  }

  Future<void> _onDownloadTap() async {
    final url = _videoUrl;
    if (url == null) return;
    // Ссылка копируется сразу, ещё до выбора альбома.
    await Clipboard.setData(ClipboardData(text: url));
    final title = _cleanTitle(await _web.getTitle());
    final existing = await _db.findVideoBySourceUrl(url);
    final albums = await _db.getAlbums();
    if (!mounted) return;

    final choice = await showSafeModalBottomSheet<_DownloadChoice>(
      context: context,
      builder: (ctx) => _DownloadSheet(
        url: url,
        title: title,
        existingTitle: existing?.title,
        albums: albums,
        initialAlbumId: _lastAlbumId,
        initialQuality: _lastQuality ?? SettingsService.instance.defaultQuality ?? 'best',
        createAlbum: (name) => _db.insertAlbum(Album(name: name)),
      ),
    );
    if (choice == null || !mounted) return;
    _lastAlbumId = choice.albumId;
    _lastAlbumName = choice.albumName;
    _lastQuality = choice.quality;

    DownloadManager.instance.enqueue(
      url: url,
      quality: choice.quality,
      albumId: choice.albumId,
      albumName: choice.albumName,
      // Название и обложка подтянутся в очереди, как только yt-dlp их узнает.
      infoFuture: LocalYtdlpService.instance.fetchInfo(url).then<VideoInfo?>((v) => v).catchError((_) => null),
      onDone: (video) => _snack(trf('✅ Сохранено: {0}', [video.title])),
      onError: (e) => _snack('❌ $e'),
    );
    _snack(trf('Добавлено в загрузки: {0}', [title.isEmpty ? url : title]));
  }

  @override
  Widget build(BuildContext context) {
    final purple = Theme.of(context).colorScheme.primary;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        // «Назад» сначала идёт по истории страниц YouTube, и только потом закрывает экран.
        if (await _web.canGoBack()) {
          await _web.goBack();
        } else if (mounted) {
          Navigator.of(context).pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          // Крестик закрывает YouTube сразу, не проходя историю страниц.
          leading: IconButton(
            tooltip: tr('Закрыть'),
            icon: const Icon(Icons.close),
            onPressed: () => Navigator.of(context).pop(),
          ),
          title: const Text('YouTube'),
          actions: [
            if (_videoUrl != null)
              IconButton(
                tooltip: tr('Копировать ссылку'),
                icon: const Icon(Icons.link),
                onPressed: _copyLink,
              ),
            IconButton(
              tooltip: tr('Обновить'),
              icon: const Icon(Icons.refresh),
              onPressed: () => _web.reload(),
            ),
          ],
        ),
        body: Column(children: [
          if (_progress < 100) LinearProgressIndicator(value: _progress / 100, minHeight: 2),
          Expanded(child: WebViewWidget(controller: _web)),
        ]),
        bottomNavigationBar: _videoUrl == null
            ? null
            : SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: FilledButton.icon(
                    onPressed: _onDownloadTap,
                    icon: const Icon(Icons.download),
                    label: Text(tr('Скачать это видео')),
                    style: FilledButton.styleFrom(
                      backgroundColor: purple,
                      minimumSize: const Size.fromHeight(48),
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

/// Шторка «куда и в каком качестве скачать».
class _DownloadSheet extends StatefulWidget {
  final String url;
  final String title;
  final String? existingTitle;
  final List<Album> albums;
  final int? initialAlbumId;
  final String initialQuality;
  final Future<int> Function(String name) createAlbum;

  const _DownloadSheet({
    required this.url,
    required this.title,
    required this.existingTitle,
    required this.albums,
    required this.initialAlbumId,
    required this.initialQuality,
    required this.createAlbum,
  });

  @override
  State<_DownloadSheet> createState() => _DownloadSheetState();
}

class _DownloadSheetState extends State<_DownloadSheet> {
  late List<Album> _albums = List.of(widget.albums);
  late int? _albumId = _albums.any((a) => a.id == widget.initialAlbumId) ? widget.initialAlbumId : null;
  late String _quality = widget.initialQuality;

  List<MapEntry<String, String>> get _qualities {
    final base = <MapEntry<String, String>>[
      MapEntry('best', tr('Лучшее')),
      const MapEntry('1080', '1080p'),
      const MapEntry('720', '720p'),
      const MapEntry('480', '480p'),
      const MapEntry('360', '360p'),
      MapEntry('audio_m4a', tr('Только звук (m4a)')),
      MapEntry('audio_mp3', tr('Только звук (mp3)')),
    ];
    // Качество «по умолчанию» из настроек может быть нестандартным (например, 1440).
    if (!base.any((e) => e.key == _quality)) base.insert(1, MapEntry(_quality, '${_quality}p'));
    return base;
  }

  Future<void> _createAlbum() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: const Color(0xFF16161E),
        title: Text(tr('Новый альбом')),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(hintText: tr('Название')),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogCtx), child: Text(tr('Отмена'))),
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, ctrl.text.trim()),
            child: Text(tr('Создать')),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (name == null || name.isEmpty) return;
    final id = await widget.createAlbum(name);
    if (!mounted) return;
    setState(() {
      _albums = [Album(id: id, name: name), ..._albums];
      _albumId = id;
    });
  }

  @override
  Widget build(BuildContext context) {
    final purple = Theme.of(context).colorScheme.primary;
    final albumName = _albums.where((a) => a.id == _albumId).map((a) => a.name).firstOrNull;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.check_circle, color: Colors.greenAccent, size: 18),
          const SizedBox(width: 8),
          Text(tr('Ссылка скопирована'), style: const TextStyle(color: Colors.greenAccent, fontSize: 13)),
        ]),
        const SizedBox(height: 8),
        if (widget.title.isNotEmpty)
          Text(widget.title, maxLines: 2, overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        Text(widget.url, maxLines: 1, overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white54, fontSize: 12)),
        if (widget.existingTitle != null) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.orange.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(children: [
              const Icon(Icons.info_outline, color: Colors.orangeAccent, size: 18),
              const SizedBox(width: 8),
              Expanded(child: Text(trf('Уже в библиотеке: «{0}»', [widget.existingTitle!]),
                  style: const TextStyle(fontSize: 13))),
            ]),
          ),
        ],
        const SizedBox(height: 16),
        Text(tr('Альбом'), style: const TextStyle(color: Colors.white54, fontSize: 12)),
        ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.folder_off_outlined),
          title: Text(tr('Без альбома')),
          trailing: _albumId == null ? Icon(Icons.check, color: purple) : null,
          onTap: () => setState(() => _albumId = null),
        ),
        for (final a in _albums)
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.folder_outlined),
            title: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: _albumId == a.id ? Icon(Icons.check, color: purple) : null,
            onTap: () => setState(() => _albumId = a.id),
          ),
        ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.create_new_folder_outlined, color: purple),
          title: Text(tr('Новый альбом…'), style: TextStyle(color: purple)),
          onTap: _createAlbum,
        ),
        const SizedBox(height: 8),
        Text(tr('Качество'), style: const TextStyle(color: Colors.white54, fontSize: 12)),
        const SizedBox(height: 6),
        Wrap(spacing: 8, runSpacing: 4, children: [
          for (final q in _qualities)
            ChoiceChip(
              label: Text(q.value),
              selected: _quality == q.key,
              onSelected: (_) => setState(() => _quality = q.key),
            ),
        ]),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: () => Navigator.pop(context, _DownloadChoice(_albumId, albumName, _quality)),
          icon: const Icon(Icons.download),
          label: Text(widget.existingTitle != null ? tr('Скачать ещё раз') : tr('Скачать')),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
        ),
      ]),
    );
  }
}
