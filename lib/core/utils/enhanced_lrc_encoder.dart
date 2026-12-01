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
    buf.writeln('[ti:${title.replaceAll('\n', ' ').trim()}]');
    buf.writeln('[ar:${artist.replaceAll('\n', ' ').trim()}]');
    buf.writeln('[by:MD3Music 歌词下载]');
    for (final row in rows) {
      buf.writeln(row.text);
      final t = _nearest(trans, row.ms, usedTrans);
      if (t != null) buf.writeln('${_fmt(row.ms)}$t');
      final r = _nearest(roma, row.ms, usedRoma);
      if (r != null) buf.writeln('${_fmt(row.ms)}$r');
    }
    return buf.toString().trimRight() + '\n';
  }

  /// KRC 明文 → 尖括号逐字行。无逐字信息的行（间奏）只留行时间戳。
  static List<_Row> _fromKrc(String text) {
    final List<_Row> out = <_Row>[];
    for (final line in KrcParser.parse(text)) {
      final stamp = _fmt(line.startTime);
      if (line.words.isEmpty) {
        final plain = line.text == '\u00A0' ? '' : line.text.trim();
        out.add(_Row(line.startTime, '$stamp$plain'));
        continue;
      }
      final sb = StringBuffer(stamp);
      for (final w in line.words) {
        sb.write('<${_fmt(w.startTime)}>${w.text}');
      }
      out.add(_Row(line.startTime, sb.toString()));
    }
    return out;
  }

  /// 无 KRC 时降级：普通 LRC 原样保留（逐字能力缺失，但翻译/音译照常补）。
  static List<_Row> _fromLrc(String text) {
    final List<_Row> out = <_Row>[];
    for (final raw in text.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final m = _lineStamp.firstMatch(line);
      if (m == null) continue;
      final ms = _ms(m);
      final body = line.replaceAll(_anyStamp, '').trim();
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
      final body = line.replaceAll(_anyStamp, '').trim();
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

  static String _fmt(int ms) {
    final min = (ms ~/ 60000).toString().padLeft(2, '0');
    final sec = ((ms % 60000) ~/ 1000).toString().padLeft(2, '0');
    final millis = (ms % 1000).toString().padLeft(3, '0');
    return '[$min:$sec.$millis]';
  }
}

class _Row {
  final int ms;
  final String text;
  const _Row(this.ms, this.text);
}
