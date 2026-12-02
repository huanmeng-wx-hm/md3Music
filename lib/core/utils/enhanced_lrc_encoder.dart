import '../../services/kugou_api/kugou_models.dart';
import '../../widgets/apple_lyrics/parsers/krc_parser.dart';

/// 把酷狗返回的 KRC / LRC + 翻译 + 音译，合成一份「增强型 LRC」。
///
/// 增强型 LRC = 行首方括号时间戳 + 每个字前尖括号时间戳：
/// ```
/// [00:08.467]<00:08.467>湘<00:08.803>女<00:09.035>怨
/// [00:08.467]湘女怨（翻译行）
/// [00:08.467]xiang nv yuan（音译行）
/// ```
/// 翻译与音译复用原文行的时间戳，作为紧随其后的独立行写入同一个文件，
/// 分享 / 嵌入都只带这一份；没有翻译或音译时不写对应行。
class EnhancedLrcEncoder {
  EnhancedLrcEncoder._();

  static final RegExp _lineStamp = RegExp(r'^\[(\d{1,3}):(\d{1,2})(?:\.(\d{1,3}))?\]');
  static final RegExp _anyStamp = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:\.(\d{1,3}))?\]');

  static String build({
    required KugouLyric lyric,
    required String title,
    required String artist,
  }) {
    final krc = lyric.decodedKrcContent;
    final plain = lyric.decodedContent ?? lyric.content;

    final List<_Row> rows = <_Row>[];
    if (krc != null && krc.trim().isNotEmpty) {
      rows.addAll(_fromKrc(krc));
    } else {
      rows.addAll(_fromLrc(plain ?? ''));
    }
    if (rows.isEmpty) return '';

    final trans = _side(lyric.translatedContent);
    final roma = _side(lyric.romaContent);
    final usedTrans = <int>{};
    final usedRoma = <int>{};

    final buf = StringBuffer();
    buf.writeln('[ti:${_safeBody(title)}]');
    buf.writeln('[ar:${_safeBody(artist)}]');
    buf.writeln('[by:MD3Music 歌词下载]');
    for (final row in rows) {
      buf.writeln(row.text);
      final t = _nearest(trans, row.ms, usedTrans);
      if (t != null) buf.writeln('${_fmt(row.ms)}${_safeBody(t)}');
      final r = _nearest(roma, row.ms, usedRoma);
      if (r != null) buf.writeln('${_fmt(row.ms)}${_safeBody(r)}');
    }
    return buf.toString().trimRight() + '\n';
  }

  /// KRC 明文 → 尖括号逐字行。无逐字信息的行（间奏）只留行时间戳。
  ///
  /// 注意：行首用 `[mm:ss.mmm]`，字级标签用**裸** `mm:ss.mmm` 包在尖括号里，
  /// 即 `<00:08.803>字`。绝不能写成 `<[00:08.803]>字` —— 尖括号里再套一层
  /// 方括号不是增强 LRC，播放器会直接读废。
  static List<_Row> _fromKrc(String text) {
    final List<_Row> out = <_Row>[];
    for (final line in KrcParser.parse(text)) {
      final stamp = _fmt(line.startTime);
      if (line.words.isEmpty) {
        final plain = line.text == '\u00A0' ? '' : _safeBody(line.text);
        out.add(_Row(line.startTime, '$stamp$plain'));
        continue;
      }
      final sb = StringBuffer(stamp);
      for (final w in line.words) {
        final word = _safeWord(w.text);
        if (word.isEmpty) continue;
        final at = w.startTime < 0 ? 0 : w.startTime;
        sb.write('<${_fmtBare(at)}>$word');
      }
      if (sb.length == stamp.length) {
        out.add(_Row(line.startTime, stamp));
      } else {
        out.add(_Row(line.startTime, sb.toString()));
      }
    }
    return out;
  }

  /// 字文本净化：去掉换行/控制字符，并把会被误认成标签的尖括号、方括号
  /// 换成全角。不净化时，KRC 里偶然夹的换行会把一行 LRC 撕成几段无时间戳
  /// 的续行，歌词直接报废。普通空格保留（英文歌词单词间不能吃掉）。
  static String _safeWord(String raw) => raw
      .replaceAll(RegExp(r'[\r\n\t\u0000-\u001f\u007f]'), '')
      .replaceAll('<', '\u2039')
      .replaceAll('>', '\u203a')
      .replaceAll('[', '\u3010')
      .replaceAll(']', '\u3011');

  /// 行级正文（间奏行 / LRC 降级 / 翻译音译行）同样不许出现物理换行。
  static String _safeBody(String raw) => _safeWord(raw).trim();

  /// 无 KRC 时降级：普通 LRC 原样保留（逐字能力缺失，但翻译/音译照常补）。
  static List<_Row> _fromLrc(String text) {
    final List<_Row> out = <_Row>[];
    for (final raw in text.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final m = _lineStamp.firstMatch(line);
      if (m == null) continue;
      final ms = _ms(m);
      final body = _safeBody(line.replaceAll(_anyStamp, ''));
      if (body.isEmpty) continue;
      out.add(_Row(ms, '${_fmt(ms)}$body'));
    }
    return out;
  }

  /// 翻译 / 音译 LRC → 时间戳索引。同一时间戳可有多行。
  static Map<int, List<String>> _side(String? text) {
    final map = <int, List<String>>{};
    if (text == null || text.trim().isEmpty) return map;
    for (final raw in text.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      final stamps = _anyStamp.allMatches(line).toList();
      if (stamps.isEmpty) continue;
      final body = _safeBody(line.replaceAll(_anyStamp, ''));
      if (body.isEmpty) continue;
      for (final m in stamps) {
        final ms = _ms(m);
        map.putIfAbsent(ms, () => <String>[]).add(body);
      }
    }
    return map;
  }

  /// 优先取同时间戳；差 2 秒内取最近一条，且每条只用一次。
  static String? _nearest(Map<int, List<String>> side, int ms, Set<int> used) {
    if (side.isEmpty) return null;
    final exact = side[ms];
    if (exact != null && exact.isNotEmpty) {
      for (var i = 0; i < exact.length; i++) {
        final key = ms * 10000 + i;
        if (!used.contains(key)) {
          used.add(key);
          return exact[i];
        }
      }
    }
    int? best;
    String? value;
    for (final entry in side.entries) {
      final delta = (entry.key - ms).abs();
      if (delta > 2000) continue;
      if (best == null || delta < best) {
        for (var i = 0; i < entry.value.length; i++) {
          final key = entry.key * 10000 + i;
          if (!used.contains(key)) {
            best = delta;
            value = entry.value[i];
            used.add(key);
            break;
          }
        }
      }
    }
    return value;
  }

  static int _ms(RegExpMatch m) {
    final min = int.tryParse(m.group(1) ?? '0') ?? 0;
    final sec = int.tryParse(m.group(2) ?? '0') ?? 0;
    var frac = m.group(3) ?? '0';
    if (frac.length == 1) frac = '${frac}00';
    if (frac.length == 2) frac = '${frac}0';
    return min * 60000 + sec * 1000 + (int.tryParse(frac) ?? 0);
  }

  /// 裸时间戳 `mm:ss.mmm`（不带方括号），专供 `<...>` 字级标签使用。
  static String _fmtBare(int ms) {
    final t = ms < 0 ? 0 : ms;
    final min = (t ~/ 60000).toString().padLeft(2, '0');
    final sec = ((t % 60000) ~/ 1000).toString().padLeft(2, '0');
    final millis = (t % 1000).toString().padLeft(3, '0');
    return '$min:$sec.$millis';
  }

  /// 行首时间戳 `[mm:ss.mmm]`。
  static String _fmt(int ms) => '[${_fmtBare(ms)}]';
}

class _Row {
  final int ms;
  final String text;
  const _Row(this.ms, this.text);
}
