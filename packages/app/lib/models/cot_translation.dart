/// DSH 的思考翻译（`cotTranslation/*`）数据模型与分片工具。
///
/// 宿主用「实验包 + 翻译服务」暴露两个 RPC：`cotTranslation/limits` 读
/// 当前接受的翻译服务/目标语言与单次文本上限，`cotTranslation/translate`
/// 翻译一段文本。App 只把展开的**思考**内容送过去，工具参数不翻。
library;

/// 宿主接受的翻译偏好。
class CotTranslationPreferences {
  const CotTranslationPreferences({
    required this.provider,
    required this.targetLanguage,
  });

  /// `google` / `bing` / `deepseek-account` / `deepseek-official`。
  final String provider;

  /// BCP 47 语言代码，或 `auto`（跟随界面语言）。
  final String targetLanguage;

  static CotTranslationPreferences? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final provider = raw['provider'];
    final targetLanguage = raw['targetLanguage'];
    if (provider is! String || provider.isEmpty) return null;
    if (targetLanguage is! String || targetLanguage.isEmpty) return null;
    return CotTranslationPreferences(
      provider: provider,
      targetLanguage: targetLanguage,
    );
  }
}

/// `cotTranslation/limits` 的回包。
class CotTranslationSnapshot {
  const CotTranslationSnapshot({
    required this.maxTextChars,
    required this.preferences,
    required this.availableProviders,
  });

  /// 单次请求允许的最大 UTF-16 文本长度。
  final int maxTextChars;

  /// 宿主当前接受的翻译服务与目标语言。
  final CotTranslationPreferences preferences;

  /// 这台宿主当前可用的翻译服务。
  final List<String> availableProviders;

  static CotTranslationSnapshot? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final maxTextChars = raw['maxTextChars'];
    final preferences = CotTranslationPreferences.tryParse(raw['preferences']);
    if (maxTextChars is! int || maxTextChars <= 0 || preferences == null) {
      return null;
    }
    final rawProviders = raw['availableProviders'];
    final providers = <String>[];
    if (rawProviders is List) {
      for (final item in rawProviders) {
        if (item is String && item.isNotEmpty) providers.add(item);
      }
    }
    return CotTranslationSnapshot(
      maxTextChars: maxTextChars,
      preferences: preferences,
      availableProviders: List<String>.unmodifiable(providers),
    );
  }
}

/// 翻译分片；[suffix] 是原文里紧跟这段之后的空白/分隔符，拼回译文时原样带回去。
class TranslationFragment {
  const TranslationFragment({required this.text, required this.suffix});

  final String text;
  final String suffix;
}

/// 把原始思考文本按 `maxTextChars`（UTF-16 代码单元）切块，保留段落间空白。
///
/// 和 PC 端 `reasoningFragments` 的规则一致：优先在空行分段；单段太长时
/// 在末尾的空白边界切，避免把 UTF-16 代理对切成两半。打开面板时文本已经
/// 是完整原文，所以每块都当成可翻译的完整片段。
List<TranslationFragment> reasoningTranslationFragments(
  String text,
  int maxTextChars,
) {
  final limit = maxTextChars <= 0 ? text.length : maxTextChars;
  final result = <TranslationFragment>[];
  final separator = RegExp(r'\r?\n(?:[\t ]*\r?\n)+');
  final matches = separator.allMatches(text).toList();
  var start = 0;

  void pushChunk(String value, String suffix) {
    result.add(TranslationFragment(text: value, suffix: suffix));
  }

  for (var i = 0; i <= matches.length; i++) {
    final match = i < matches.length ? matches[i] : null;
    var remaining = text.substring(start, match?.start ?? text.length);

    while (remaining.length > limit && limit > 0) {
      var cut = limit;
      // 不要把代理对切成两半。
      if (cut > 0) {
        final unit = remaining.codeUnitAt(cut - 1);
        if (unit >= 0xD800 && unit <= 0xDBFF) cut--;
      }
      // 尽量在空白边界切，别从单词中间断开。
      final window = remaining.substring(0, cut);
      final whitespace = RegExp(r'\s+\S*$').firstMatch(window);
      if (whitespace != null && whitespace.start > 0) {
        cut = whitespace.start;
      }
      if (cut <= 0) cut = 1;

      final source = remaining.substring(0, cut);
      remaining = remaining.substring(cut);
      final leading = RegExp(r'^\s+').firstMatch(remaining);
      final suffix = leading?.group(0) ?? '';
      remaining = remaining.substring(suffix.length);
      pushChunk(source, suffix);
    }

    pushChunk(remaining, match?.group(0) ?? '');
    if (match == null) break;
    start = match.end;
  }

  return result;
}

/// 这段思考是不是已经是中文；是中文就不必再给翻译入口。
///
/// 按汉字占「汉字 + 拉丁字母 + 假名 + 韩文」的比例粗略判断。日文（含假名）、
/// 韩文和英文都会判成非中文。纯数字/符号/代码（没有任何字母）也返回 true，
/// 免得为一段 JSON 或算式弹翻译按钮。
bool isMostlyChinese(String text) {
  var han = 0;
  var latin = 0;
  var kana = 0;
  var hangul = 0;
  for (final rune in text.runes) {
    if ((rune >= 0x4E00 && rune <= 0x9FFF) ||
        (rune >= 0x3400 && rune <= 0x4DBF)) {
      han++;
    } else if ((rune >= 0x61 && rune <= 0x7A) ||
        (rune >= 0x41 && rune <= 0x5A)) {
      latin++;
    } else if (rune >= 0x3040 && rune <= 0x30FF) {
      kana++;
    } else if (rune >= 0xAC00 && rune <= 0xD7AF) {
      hangul++;
    }
  }
  final total = han + latin + kana + hangul;
  if (total == 0) return true;
  // 有假名基本是日文；日文里的汉字再多也不算中文。
  if (kana > 0) return false;
  return han / total >= 0.5;
}
