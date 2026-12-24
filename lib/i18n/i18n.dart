import 'dart:ui' show PlatformDispatcher;
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'translations.dart';

/// Язык интерфейса: 'en' или 'uk'. Если выбор не сохранён (первый запуск, а также у тех, кто
/// раньше выбрал убранный русский), берётся язык системы: украинский — если система на
/// украинском, иначе английский.
///
/// Как это устроено: в коде каждая видимая строка записана как `tr('исходный
/// текст')` (или `trf('шаблон {0}', [значение])` для строк со вставками), а в
/// `translations.dart` для этого ключа лежат три значения [исходный текст, English,
/// українська]. Первое значение (русское) — это сам ключ: на экране оно больше не
/// показывается, а нужно только как ключ поиска. Строки, которых в словаре нет, показываются
/// как есть (то есть по-русски) — поэтому для каждой новой строки обязательно добавляйте en и uk.
/// Пользовательские данные (названия видео, альбомов) через `tr` не проходят и никогда не
/// переводятся.
class I18n {
  I18n._();

  static const Map<String, String> languages = {
    'en': 'English',
    'uk': 'Українська',
  };

  static String _lang = 'en';
  static const String _prefsKey = 'language';

  static String get lang => _lang;
  // Колонки словаря: 0 — исходный текст (не показывается), 1 — English, 2 — українська.
  static int get _index => _lang == 'uk' ? 2 : 1;

  static String _systemLanguage() {
    final code = PlatformDispatcher.instance.locale.languageCode;
    return code == 'uk' ? 'uk' : 'en';
  }

  /// Читает сохранённый язык (вызывать до runApp). Нет сохранённого или он больше не
  /// поддерживается ('ru') — берём язык системы.
  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_prefsKey);
    _lang = (saved != null && languages.containsKey(saved)) ? saved : _systemLanguage();
  }

  /// Меняет язык, сохраняет выбор и перерисовывает уже открытые экраны.
  static Future<void> setLanguage(String code) async {
    if (!languages.containsKey(code) || code == _lang) return;
    _lang = code;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, code);
    _rebuildAll();
  }

  /// Принудительно перестраивает всё дерево виджетов: строки берутся через tr() в
  /// build(), поэтому после смены языка нужно один раз пересобрать экраны (в том
  /// числе const-виджеты, которые иначе пропустили бы обновление).
  static void _rebuildAll() {
    void rebuild(Element element) {
      element.markNeedsBuild();
      element.visitChildren(rebuild);
    }

    WidgetsBinding.instance.rootElement?.visitChildren(rebuild);
  }

  static String _translate(String key) {
    final entry = kTranslations[key];
    if (entry == null) return key;
    final value = entry[_index];
    return value.isEmpty ? key : value;
  }
}

/// Перевод строки интерфейса. [key] — исходный текст из кода.
String tr(String key) => I18n._translate(key);

/// Перевод строки со вставками: в ключе и переводе места подстановки — {0}, {1}…
String trf(String key, List<Object?> args) {
  var text = I18n._translate(key);
  for (var i = 0; i < args.length; i++) {
    text = text.replaceAll('{$i}', '${args[i]}');
  }
  return text;
}
