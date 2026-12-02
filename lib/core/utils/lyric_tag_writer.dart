import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'local_lyric_loader.dart';

enum LyricEmbedKind { embedded, sidecar, failed }

class LyricEmbedResult {
  final LyricEmbedKind kind;
  final String message;
  const LyricEmbedResult(this.kind, this.message);

  bool get ok => kind != LyricEmbedKind.failed;
}

/// 把一份增强 LRC 文本写进音频文件的歌词标签里。
///
/// 支持：MP3（ID3v2.3 USLT）、FLAC（Vorbis Comment LYRICS=）、
/// M4A/MP4（©lyr，仅当 moov 位于文件尾部时，避免 stco 偏移失效）。
/// 其余格式、或结构不满足时，降级为「歌曲同目录放同名 .lrc」外挂。
///
/// 三条硬保护：
/// 1. 音频数据区一个字节都不改，只在头部标签区增删；
/// 2. 先写临时文件，再用仓内 LocalLyricLoader 读回校验，读不回就不覆盖；
/// 3. 原文件先改名成 .lyrbak，替换失败自动还原，绝不留下半截文件。
class LyricTagWriter {
  LyricTagWriter._();

  static const int _probeLimit = 16 * 1024 * 1024;

  static Future<LyricEmbedResult> embed(
    String audioPath,
    String lrcText,
  ) async {
    final text = lrcText.trimRight();
    if (text.isEmpty) {
      return const LyricEmbedResult(
          LyricEmbedKind.failed, '歌词文件是空的，未改动歌曲');
    }
    final file = File(audioPath);
    if (!await file.exists()) {
      return const LyricEmbedResult(
          LyricEmbedKind.failed, '歌曲文件不存在，未改动');
    }
    final name = audioPath.split(Platform.pathSeparator).last.toLowerCase();
    final dot = name.lastIndexOf('.');
    final ext = dot > 0 ? name.substring(dot) : '';
    const supported = <String>{'.mp3', '.flac', '.m4a', '.mp4'};
    if (!supported.contains(ext)) {
      return _sidecar(audioPath, text, '这种格式不写标签');
    }

    String? tmpPath;
    try {
      final raf = await file.open();
      _Plan? plan;
      try {
        final len = await raf.length();
        if (ext == '.mp3') {
          plan = await _mp3Plan(raf, len, text);
        } else if (ext == '.flac') {
          plan = await _flacPlan(raf, len, text);
        } else {
          plan = await _mp4Plan(raf, len, text);
        }
      } finally {
        await raf.close();
      }
      if (plan == null) {
        return _sidecar(audioPath, text, '标签结构不适合原地写入');
      }

      final dir = file.parent.path;
      final stem = audioPath.split(Platform.pathSeparator).last;
      tmpPath = '$dir${Platform.pathSeparator}.$stem.lyrtmp$ext';
      final tmp = File(tmpPath);
      if (await tmp.exists()) await tmp.delete();

      final src = await file.open();
      final out = await tmp.open(mode: FileMode.write);
      try {
        final buf = Uint8List(1024 * 1024);
        await src.setPosition(0);
        if (plan.prefixLen > 0) {
          var left = plan.prefixLen;
          while (left > 0) {
            final want = left < buf.length ? left : buf.length;
            final n = await src.readInto(buf, 0, want);
            if (n <= 0) break;
            await out.writeFrom(buf, 0, n);
            left -= n;
          }
        }
        await out.writeFrom(Uint8List.fromList(plan.header));
        await src.setPosition(plan.copyFrom);
        while (true) {
          final n = await src.readInto(buf);
          if (n <= 0) break;
          await out.writeFrom(buf, 0, n);
        }
      } finally {
        await src.close();
        await out.close();
      }

      // 复用仓内现成的内嵌歌词读取器做写后自检。
      final back = LocalLyricLoader.readEmbeddedOnly(tmpPath);
      if (back == null || back.trim() != text.trim()) {
        await tmp.delete();
        tmpPath = null;
        return _sidecar(audioPath, text, '写后校验没读回歌词');
      }

      await _replaceAtomically(file, tmpPath);
      tmpPath = null;
      return const LyricEmbedResult(
          LyricEmbedKind.embedded, '歌词已写进音频标签');
    } catch (_) {
      if (tmpPath != null) {
        try {
          await File(tmpPath).delete();
        } catch (_) {}
      }
      return _sidecar(audioPath, text, '写入过程异常，已保留原文件');
    }
  }

  // ---------------------------------------------------------------- MP3

  static Future<_Plan?> _mp3Plan(
      RandomAccessFile rf, int len, String text) async {
    await rf.setPosition(0);
    final head = rf.readSync(len < 10 ? len : 10);
    int audioStart = 0;
    int version = 3;
    final kept = <int>[];

    if (head.length >= 10 &&
        head[0] == 0x49 &&
        head[1] == 0x44 &&
        head[2] == 0x33) {
      version = head[3];
      if (version != 3 && version != 4) return null;
      final flags = head[5];
      // unsynchronisation 会让「原样搬旧帧」失真，遇到直接降级外挂。
      if ((flags & 0x80) != 0) return null;
      final tagSize = _ss(head, 6);
      if (tagSize <= 0 || tagSize > _probeLimit) return null;
      audioStart = 10 + tagSize + ((flags & 0x10) != 0 ? 10 : 0);
      final body = rf.readSync(tagSize);
      var p = 0;
      if ((flags & 0x40) != 0) {
        p = version == 4 ? _ss(body, 0) : 4 + _be32(body, 0);
        if (p < 0 || p > body.length) return null;
      }
      while (p + 10 <= body.length) {
        final id = String.fromCharCodes(body.sublist(p, p + 4));
        if (!RegExp(r'^[A-Z0-9]{4}$').hasMatch(id)) break;
        final sz = version == 4 ? _ss(body, p + 4) : _be32(body, p + 4);
        final end = p + 10 + sz;
        if (sz <= 0 || end > body.length) break;
        if (id != 'USLT' && id != 'SYLT') {
          kept.addAll(body.sublist(p, end));
        }
        p = end;
      }
    }

    // USLT：UTF-8(0x03) + 'eng' + 空描述符终止符 + 正文
    final payload = <int>[
      0x03, 0x65, 0x6E, 0x67, 0x00,
      ...utf8.encode(text),
    ];
    final frame = <int>[
      ...'USLT'.codeUnits,
      ..._be32b(payload.length),
      0x00, 0x00,
      ...payload,
    ];
    final newBody = <int>[...kept, ...frame];
    final tag = <int>[
      0x49, 0x44, 0x33, // ID3
      0x03, 0x00, // v2.3 / revision
      0x00, // flags：无 unsync / 无 ext header / 无 footer
      ..._ssBytes(newBody.length),
      ...newBody,
    ];
    return _Plan(tag, audioStart, 0);
  }

  // ---------------------------------------------------------------- FLAC

  static Future<_Plan?> _flacPlan(
      RandomAccessFile rf, int len, String text) async {
    await rf.setPosition(0);
    final probe = len < _probeLimit ? len : _probeLimit;
    final bytes = rf.readSync(probe);
    if (bytes.length < 4 ||
        String.fromCharCodes(bytes.sublist(0, 4)) != 'fLaC') {
      return null;
    }
    final blocks = <_Block>[];
    var off = 4;
    var last = false;
    while (!last && off + 4 <= bytes.length) {
      final h = bytes[off];
      final type = h & 0x7F;
      last = (h & 0x80) != 0;
      final blen = (bytes[off + 1] << 16) |
          (bytes[off + 2] << 8) |
          bytes[off + 3];
      if (off + 4 + blen > bytes.length) return null;
      blocks.add(_Block(h, type, off + 4, blen));
      off += 4 + blen;
    }
    if (blocks.isEmpty) return null;
    final audioStart = off;

    final needInsert = !blocks.any((b) => b.type == 4);
    final out = <int>[...'fLaC'.codeUnits];
    for (var i = 0; i < blocks.length; i++) {
      final b = blocks[i];
      List<int> payload;
      if (b.type == 4) {
        payload = _rebuildVorbis(
            bytes.sublist(b.start, b.start + b.len), text);
        if (payload.isEmpty) return null;
      } else {
        payload = bytes.sublist(b.start, b.start + b.len);
      }
      // 要在末尾追加新块时，原最后一块不能再带 last 标记。
      var headerByte = b.header;
      if (needInsert && i == blocks.length - 1) headerByte &= 0x7F;
      out.addAll(<int>[
        headerByte,
        (payload.length >> 16) & 0xFF,
        (payload.length >> 8) & 0xFF,
        payload.length & 0xFF,
        ...payload,
      ]);
    }
    if (needInsert) {
      // FLAC 只要求 STREAMINFO 在第一块，VORBIS_COMMENT 放最后合法。
      final fresh = _newVorbis(text);
      out.addAll(<int>[
        0x84, // type=4 + last
        (fresh.length >> 16) & 0xFF,
        (fresh.length >> 8) & 0xFF,
        fresh.length & 0xFF,
        ...fresh,
      ]);
    }
    return _Plan(out, audioStart, 0);
  }

  static List<int> _rebuildVorbis(List<int> p, String text) {
    if (p.length < 8) return <int>[];
    final bd = ByteData.sublistView(Uint8List.fromList(p));
    final vendorLen = bd.getUint32(0, Endian.little);
    var q = 4 + vendorLen;
    if (q + 4 > p.length) return <int>[];
    final count = bd.getUint32(q, Endian.little);
    q += 4;
    if (count > 4096) return <int>[];
    final entries = <List<int>>[];
    for (var i = 0; i < count; i++) {
      if (q + 4 > p.length) return <int>[];
      final clen = bd.getUint32(q, Endian.little);
      q += 4;
      if (clen < 0 || q + clen > p.length) return <int>[];
      final raw = p.sublist(q, q + clen);
      q += clen;
      final s = utf8.decode(raw, allowMalformed: true);
      final eq = s.indexOf('=');
      if (eq > 0 && s.substring(0, eq).toUpperCase() == 'LYRICS') continue;
      entries.add(raw);
    }
    entries.add(utf8.encode('LYRICS=$text'));
    return _packVorbis(p.sublist(4, 4 + vendorLen), entries);
  }

  static List<int> _newVorbis(String text) => _packVorbis(
      <int>[], <List<int>>[utf8.encode('LYRICS=$text')]);

  static List<int> _packVorbis(List<int> vendor, List<List<int>> entries) {
    final b = BytesBuilder();
    b.add(_le32(vendor.length));
    b.add(vendor);
    b.add(_le32(entries.length));
    for (final e in entries) {
      b.add(_le32(e.length));
      b.add(e);
    }
    return b.takeBytes();
  }

  // ---------------------------------------------------------------- M4A

  static Future<_Plan?> _mp4Plan(
      RandomAccessFile rf, int len, String text) async {
    final moov = await _findTopAtom(rf, len, 'moov'.codeUnits);
    if (moov == null) return null;
    // moov 变大时，若它后面还有 mdat，stco 绝对偏移会全部失效。
    // 只允许 moov 基本位于文件尾部（后面最多几 KB 的 free/skip）。
    if (len - moov.end > 4096) return null;

    await rf.setPosition(moov.start);
    final moovBytes = rf.readSync(moov.end - moov.start);
    final moovAtoms = _atoms(moovBytes, 8, moovBytes.length);
    final udtaAtom = _first(moovAtoms, 'udta'.codeUnits);
    if (udtaAtom == null) return null;

    final udtaBytes = moovBytes.sublist(udtaAtom.start, udtaAtom.end);
    final udtaAtoms = _atoms(udtaBytes, 8, udtaBytes.length);
    final metaAtom = _first(udtaAtoms, 'meta'.codeUnits);
    if (metaAtom == null) return null;

    final metaBytes = udtaBytes.sublist(metaAtom.start, metaAtom.end);
    // meta 内容开头 4 字节是 version/flags。
    if (metaBytes.length < 12) return null;
    final metaAtoms = _atoms(metaBytes, 12, metaBytes.length);
    final ilstAtom = _first(metaAtoms, 'ilst'.codeUnits);
    if (ilstAtom == null) return null;

    final ilstBytes = metaBytes.sublist(ilstAtom.start, ilstAtom.end);
    final ilstAtoms = _atoms(ilstBytes, 8, ilstBytes.length);
    final lyrType = <int>[0xA9, 0x6C, 0x79, 0x72];

    // data atom 内容：version/flags(4) + type(1) + locale(0) + UTF-8 正文
    final dataContent = <int>[
      0, 0, 0, 0,
      0, 0, 0, 1,
      0, 0, 0, 0,
      ...utf8.encode(text),
    ];
    final dataAtom = _wrap('data'.codeUnits, dataContent);
    final newLyr = _wrap(lyrType, dataAtom);

    final newIlstContent = <int>[];
    for (final a in ilstAtoms) {
      if (_eq(a.type, lyrType)) continue;
      newIlstContent.addAll(ilstBytes.sublist(a.start, a.end));
    }
    newIlstContent.addAll(newLyr);
    final newIlst = _wrap('ilst'.codeUnits, newIlstContent);

    final newMetaContent = <int>[...metaBytes.sublist(8, 12)];
    for (final a in metaAtoms) {
      if (_eq(a.type, 'ilst'.codeUnits)) {
        newMetaContent.addAll(newIlst);
      } else {
        newMetaContent.addAll(metaBytes.sublist(a.start, a.end));
      }
    }
    final newMeta = _wrap('meta'.codeUnits, newMetaContent);

    final newUdtaContent = <int>[];
    for (final a in udtaAtoms) {
      if (_eq(a.type, 'meta'.codeUnits)) {
        newUdtaContent.addAll(newMeta);
      } else {
        newUdtaContent.addAll(udtaBytes.sublist(a.start, a.end));
      }
    }
    final newUdta = _wrap('udta'.codeUnits, newUdtaContent);

    final newMoovContent = <int>[];
    for (final a in moovAtoms) {
      if (_eq(a.type, 'udta'.codeUnits)) {
        newMoovContent.addAll(newUdta);
      } else {
        newMoovContent.addAll(moovBytes.sublist(a.start, a.end));
      }
    }
    final newMoov = _wrap('moov'.codeUnits, newMoovContent);

    return _Plan(newMoov, moov.end, moov.start);
  }

  static Future<_Atom?> _findTopAtom(
      RandomAccessFile rf, int len, List<int> type) async {
    var p = 0;
    while (p + 8 <= len) {
      await rf.setPosition(p);
      final h = rf.readSync(8);
      var size = _be32(h, 0);
      var header = 8;
      if (size == 1) {
        final e = rf.readSync(8);
        size = _be64(e, 0);
        header = 16;
      } else if (size == 0) {
        size = len - p;
      }
      if (size < header || p + size > len) return null;
      if (_eq(h.sublist(4, 8), type)) return _Atom(type, p, p + size);
      p += size;
    }
    return null;
  }

  static List<_Atom> _atoms(List<int> bytes, int start, int end) {
    final out = <_Atom>[];
    var p = start;
    while (p + 8 <= end) {
      var size = _be32(bytes, p);
      var header = 8;
      if (size == 1) {
        size = _be64(bytes, p + 8);
        header = 16;
      } else if (size == 0) {
        size = end - p;
      }
      if (size < header || p + size > end) break;
      out.add(_Atom(bytes.sublist(p + 4, p + 8), p, p + size));
      p += size;
    }
    return out;
  }

  static _Atom? _first(List<_Atom> list, List<int> type) {
    for (final a in list) {
      if (_eq(a.type, type)) return a;
    }
    return null;
  }

  static List<int> _wrap(List<int> type, List<int> content) => <int>[
        ..._be32b(content.length + 8),
        ...type,
        ...content,
      ];

  // ---------------------------------------------------------------- 通用

  static Future<LyricEmbedResult> _sidecar(
      String audioPath, String text, String why) async {
    try {
      final name = audioPath.split(Platform.pathSeparator).last;
      final dot = name.lastIndexOf('.');
      final stem = dot > 0 ? name.substring(0, dot) : name;
      final side =
          '${File(audioPath).parent.path}${Platform.pathSeparator}$stem.lrc';
      final f = File(side);
      final existed = await f.exists();
      // 有歌词就覆盖：同名 .lrc 一律用本次内容重写，原音频文件不碰。
      await f.writeAsString(text, flush: true);
      return LyricEmbedResult(
        LyricEmbedKind.sidecar,
        existed
            ? '$why；已用新歌词覆盖同目录同名 .lrc（原音频未改）'
            : '$why；已放同名 .lrc 到歌曲旁（原音频未改）',
      );
    } catch (_) {
      return LyricEmbedResult(
          LyricEmbedKind.failed, '$why；外挂也没写成，原文件未动');
    }
  }

  static Future<void> _replaceAtomically(File src, String tmpPath) async {
    final bak = File('${src.path}.lyrbak');
    if (await bak.exists()) await bak.delete();
    await src.rename(bak.path);
    try {
      await File(tmpPath).rename(src.path);
      await bak.delete();
    } catch (_) {
      if (!await src.exists()) await bak.rename(src.path);
      rethrow;
    }
  }

  static bool _eq(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static int _ss(List<int> b, int o) =>
      (b[o] << 21) | (b[o + 1] << 14) | (b[o + 2] << 7) | b[o + 3];

  static List<int> _ssBytes(int v) => <int>[
        (v >> 21) & 0x7F,
        (v >> 14) & 0x7F,
        (v >> 7) & 0x7F,
        v & 0x7F,
      ];

  static int _be32(List<int> b, int o) =>
      (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];

  static int _be64(List<int> b, int o) =>
      (_be32(b, o) << 32) | _be32(b, o + 4);

  static List<int> _be32b(int v) => <int>[
        (v >> 24) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 8) & 0xFF,
        v & 0xFF,
      ];

  static List<int> _le32(int v) => <int>[
        v & 0xFF,
        (v >> 8) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 24) & 0xFF,
      ];
}

class _Plan {
  /// 拼在 tmp 里的新头部字节（ID3 tag / FLAC metadata / 新 moov）。
  final List<int> header;

  /// tmp 写完 header 后，从原文件这个偏移继续复制到末尾。
  final int copyFrom;

  /// 写 header 之前，先把原文件开头这么多字节原样复制过去（M4A 的 mdat）。
  final int prefixLen;
  const _Plan(this.header, this.copyFrom, this.prefixLen);
}

class _Block {
  final int header;
  final int type;
  final int start;
  final int len;
  const _Block(this.header, this.type, this.start, this.len);
}

class _Atom {
  final List<int> type;
  final int start;
  final int end;
  const _Atom(this.type, this.start, this.end);
}
