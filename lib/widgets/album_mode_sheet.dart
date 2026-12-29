import 'package:flutter/material.dart';
import '../models/database.dart';
import '../services/settings_service.dart';
import '../i18n/i18n.dart';
import 'safe_bottom_sheet.dart';

/// Режим воспроизведения для выбранных альбомов (или всех сразу).
void showAlbumModeSheet(BuildContext context, List<Album> albums, {int? preselectedId}) {
  final selected = <int>{if (preselectedId != null) preselectedId};
  final settings = SettingsService.instance;

  String label(PlaybackMode? mode) => mode == null
      ? tr('Как в настройках')
      : mode == PlaybackMode.music ? tr('Музыка') : tr('Видео');

  showSafeModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (sheetCtx) => StatefulBuilder(builder: (ctx, setLocal) {
      final all = albums.isNotEmpty && selected.length == albums.length;
      Future<void> apply(PlaybackMode? mode) async {
        await settings.setAlbumModes(selected.toList(), mode);
        if (ctx.mounted) setLocal(() {});
      }

      return SizedBox(
        height: MediaQuery.of(ctx).size.height * 0.7,
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(tr('Режим воспроизведения'),
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
          ),
          CheckboxListTile(
            title: Text(tr('Все альбомы')),
            value: all,
            onChanged: (_) => setLocal(() {
              if (all) {
                selected.clear();
              } else {
                selected.addAll(albums.map((a) => a.id!));
              }
            }),
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView(children: [
              for (final a in albums)
                CheckboxListTile(
                  title: Text(a.name),
                  subtitle: Text(label(settings.albumModes[a.id])),
                  value: selected.contains(a.id),
                  onChanged: (on) => setLocal(() {
                    if (on == true) {
                      selected.add(a.id!);
                    } else {
                      selected.remove(a.id);
                    }
                  }),
                ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(spacing: 8, alignment: WrapAlignment.center, children: [
              for (final mode in <PlaybackMode?>[null, PlaybackMode.video, PlaybackMode.music])
                OutlinedButton(
                  onPressed: selected.isEmpty ? null : () => apply(mode),
                  child: Text(label(mode)),
                ),
            ]),
          ),
        ]),
      );
    }),
  );
}
