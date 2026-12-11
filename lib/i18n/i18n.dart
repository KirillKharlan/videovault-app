import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'translations.dart';

/// Язык интерфейса: 'ru' (по умолчанию), 'en', 'uk'.
///
/// Как это устроено: в коде каждая видимая строка записана как `tr('исходный
/// текст')` (или `trf('шаблон {0}', [значение])` для строк со вставками), а в
/// `translations.dart` для этого ключа лежат три варианта [ru, en, uk]. Строки,
/// которых в словаре нет, показываются как есть — приложение не ломается, если
/// перевод забыли добавить. Пользовательские данные (названия видео, альбомов)
/// через `tr` не проходят и никогда не переводятся.
class I18n {
  I18n._();

  static const Map<String, String> languages = {
    'ru': 'Русский',
    'en': 'English',
    'uk': 'Українська',
  };

  static String _lang = 'ru';
  static const String _prefsKey = 'language';

  static String get lang => _lang;
  static int get _index => _lang == 'en' ? 1 : (_lang == 'uk' ? 2 : 0);

  /// Читает сохранённый язык (вызывать до runApp).
  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_prefsKey);
    if (saved != null && languages.containsKey(saved)) _lang = saved;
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
