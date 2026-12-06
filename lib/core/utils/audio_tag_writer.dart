import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 下载完成后给音频补写元信息的返回值。
enum AudioTagKind { written, skipped, failed }

class AudioTagResult {
  final AudioTagKind kind;
  final String message;
  const AudioTagResult(this.kind, this.message);

  bool get ok => kind != AudioTagKind.failed;
}

/// 给下载/复用的音频只写三样：**歌名 / 歌手 / 专辑**。
///
/// 明确不做的事：
/// - 不写内嵌封面（APIC / METADATA_BLOCK_PICTURE / covr）——文件里原本有的封面
///   原样保留，绝不新增、绝不删除、绝不替换；
/// - 不发起任何图片网络请求；
/// - 不碰歌词标签（USLT / LYRICS / ©lyr 全留给 LyricTagWriter）。
///
/// 支持：MP3（ID3v2.3 TIT2/TPE1/TALB）、
/// FLAC（Vorbis Comment TITLE/ARTIST/ALBUM）、
/// M4A/MP4（ilst ©nam/©ART/©alb，moov 在前时同步修正 stco/co64）。
///
/// 与 LyricTagWriter 同构的三条硬保护：
/// 1. 音频数据区一个字节都不改，只在标签区增删；
/// 2. 先写临时文件，再用本文件自己的探针读回校验，读不回就不覆盖；
/// 3. 原文件先改名成 .tagbak，替换失败自动还原，绝不留下半截文件。
///
/// 幂等：歌名、歌手、（需要写专辑时）专辑都在了就整份跳过，
/// 所以反复点「下载」不会反复重写正在被播放器占用的缓存文件。
class AudioTagWriter {
  AudioTagWriter._();

  static const int _probeLimit = 16 * 1024 * 1024;

  static Future<AudioTagResult> ensure(
    String audioPath, {
    required String title,
    required String artist,
    String album = '',
  }) async {
    final file = File(audioPath);
    if (!await file.exists()) {
      return const AudioTagResult(AudioTagKind.failed, '文件不存在，未改动');
    }
    final lower = audioPath.toLowerCase();
    String ext = '';
    if (lower.endsWith('.mp3')) {
      ext = '.mp3';
    } else if (lower.endsWith('.flac')) {
      ext = '.flac';
    } else if (lower.endsWith('.m4a') || lower.endsWith('.mp4')) {
      ext = '.m4a';
    }
    if (ext.isEmpty) {
      return const AudioTagResult(
          AudioTagKind.failed, '这种格式暂不写标签，未改动');
    }

    bool complete(_Flags f) =>
        f.title && f.artist && (album.isEmpty || f.album);

    final before = await _probe(File(audioPath), ext);
    if (before == null) {
      return const AudioTagResult(AudioTagKind.failed, '文件头读不了，未改动');
    }
    if (complete(before)) {
      return const AudioTagResult(
          AudioTagKind.skipped, '歌名/歌手/专辑已完整，未改动');
    }

    String? tmpPath;
    try {
      final raf = await file.open();
      _Plan? plan;
      try {
        final len = await raf.length();
        if (ext == '.mp3') {
          plan = await _mp3Plan(raf, len, title, artist, album);
        } else if (ext == '.flac') {
          plan = await _flacPlan(raf, len, title, artist, album);
        } else {
          plan = await _mp4Plan(raf, len, title, artist, album);
        }
      } finally {
        await raf.close();
      }
      if (plan == null) {
        return const AudioTagResult(
            AudioTagKind.failed, '标签结构不适合安全写入，未改动');
      }

      final dir = file.parent.path;
      final stem = audioPath.split(Platform.pathSeparator).last;
      tmpPath = '$dir${Platform.pathSeparator}.$stem.tagtmp$ext';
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

      // 写后自检：探针能在新文件里读到三样（专辑为空时只查前两样）。
      final after = await _probe(tmp, ext);
      if (after == null || !complete(after)) {
        await tmp.delete();
        tmpPath = null;
        return const AudioTagResult(
            AudioTagKind.failed, '写后校验没读回元信息，原文件未改动');
      }

      await _replaceAtomically(file, tmpPath);
      tmpPath = null;
      return const AudioTagResult(
          AudioTagKind.written, '已写入歌名/歌手/专辑');
    } catch (_) {
      if (tmpPath != null) {
        try {
          await File(tmpPath).delete();
        } catch (_) {}
      }
      return const AudioTagResult(
          AudioTagKind.failed, '写入过程异常，已保留原文件');
    }
  }

  // ---------------------------------------------------------------- 探针

  static Future<_Flags?> _probe(File f, String ext) async {
    try {
      final rf = await f.open();
      try {
        final len = await rf.length();
        await rf.setPosition(0);
        final headLen = len < _probeLimit ? len : _probeLimit;
        final head = headLen > 0 ? rf.readSync(headLen) : <int>[];
        if (ext == '.mp3') {
          return _Flags(
            _has(head, 'TIT2'),
            _has(head, 'TPE1'),
            _has(head, 'TALB'),
          );
        }
        if (ext == '.flac') {
          return _Flags(
            _has(head, 'TITLE='),
            _has(head, 'ARTIST='),
            _has(head, 'ALBUM='),
          );
        }
        final moov = await _findTopAtom(rf, len, 'moov'.codeUnits);
        if (moov == null) return _Flags(false, false, false);
        await rf.setPosition(moov.start);
        final mlen = moov.end - moov.start;
        final mb = rf.readSync(mlen > _probeLimit ? _probeLimit : mlen);
        return _Flags(
          _has(mb, String.fromCharCodes(<int>[0xA9, 0x6E, 0x61, 0x6D])),
          _has(mb, String.fromCharCodes(<int>[0xA9, 0x41, 0x52, 0x54])),
          _has(mb, String.fromCharCodes(<int>[0xA9, 0x61, 0x6C, 0x62])),
        );
      } finally {
        await rf.close();
      }
    } catch (_) {
      return null;
    }
  }

  static bool _has(List<int> bytes, String needle) =>
      latin1.decode(bytes, allowInvalid: true).contains(needle);

  // ---------------------------------------------------------------- MP3

  static Future<_Plan?> _mp3Plan(
    RandomAccessFile rf,
    int len,
    String title,
    String artist,
    String album,
  ) async {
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
      // unsynchronisation 会让「原样搬旧帧」失真，遇到直接放弃。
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
      // 只替换这三帧；APIC / USLT / SYLT 等其它帧一律原样保留。
      final replaced = <String>{'TIT2', 'TPE1'};
      if (album.isNotEmpty) replaced.add('TALB');
      while (p + 10 <= body.length) {
        final id = String.fromCharCodes(body.sublist(p, p + 4));
        if (!RegExp(r'^[A-Z0-9]{4}$').hasMatch(id)) break;
        final sz = version == 4 ? _ss(body, p + 4) : _be32(body, p + 4);
        final end = p + 10 + sz;
        if (sz <= 0 || end > body.length) break;
        if (!replaced.contains(id)) kept.addAll(body.sublist(p, end));
        p = end;
      }
    }

    final newBody = <int>[
      ...kept,
      ..._textFrame('TIT2', title),
      ..._textFrame('TPE1', artist),
      if (album.isNotEmpty) ..._textFrame('TALB', album),
    ];
    final tag = <int>[
      0x49, 0x44, 0x33,
      0x03, 0x00,
      0x00,
      ..._ssBytes(newBody.length),
      ...newBody,
    ];
    return _Plan(tag, audioStart, 0);
  }

  static List<int> _textFrame(String id, String value) {
    final payload = <int>[0x03, ...utf8.encode(value)];
    return <int>[
      ...id.codeUnits,
      ..._be32b(payload.length),
      0x00, 0x00,
      ...payload,
    ];
  }

  // ---------------------------------------------------------------- FLAC

  static Future<_Plan?> _flacPlan(
    RandomAccessFile rf,
    int len,
    String title,
    String artist,
    String album,
  ) async {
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
      final blen =
          (bytes[off + 1] << 16) | (bytes[off + 2] << 8) | bytes[off + 3];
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
            bytes.sublist(b.start, b.start + b.len), title, artist, album);
        if (payload.isEmpty) return null;
      } else {
        // PICTURE / SEEKTABLE / 封面块等全部原样搬走。
        payload = bytes.sublist(b.start, b.start + b.len);
      }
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
      final fresh = _newVorbis(title, artist, album);
      out.addAll(<int>[
        0x84,
        (fresh.length >> 16) & 0xFF,
        (fresh.length >> 8) & 0xFF,
        fresh.length & 0xFF,
        ...fresh,
      ]);
    }
    return _Plan(out, audioStart, 0);
  }

  static List<int> _rebuildVorbis(
    List<int> p,
    String title,
    String artist,
    String album,
  ) {
    if (p.length < 8) return <int>[];
    final bd = ByteData.sublistView(Uint8List.fromList(p));
    final vendorLen = bd.getUint32(0, Endian.little);
    var q = 4 + vendorLen;
    if (q + 4 > p.length) return <int>[];
    final count = bd.getUint32(q, Endian.little);
    q += 4;
    if (count > 4096) return <int>[];
    final entries = <List<int>>[];
    final drop = <String>{'TITLE', 'ARTIST'};
    if (album.isNotEmpty) drop.add('ALBUM');
    for (var i = 0; i < count; i++) {
      if (q + 4 > p.length) return <int>[];
      final clen = bd.getUint32(q, Endian.little);
      q += 4;
      if (clen < 0 || q + clen > p.length) return <int>[];
      final raw = p.sublist(q, q + clen);
      q += clen;
      final s = utf8.decode(raw, allowMalformed: true);
      final eq = s.indexOf('=');
      final k = eq > 0 ? s.substring(0, eq).toUpperCase() : '';
      // METADATA_BLOCK_PICTURE / LYRICS 等一律保留。
      if (drop.contains(k)) continue;
      entries.add(raw);
    }
    entries.addAll(_metaEntries(title, artist, album));
    return _packVorbis(p.sublist(4, 4 + vendorLen), entries);
  }

  static List<int> _newVorbis(String title, String artist, String album) =>
      _packVorbis(<int>[], _metaEntries(title, artist, album));

  static List<List<int>> _metaEntries(
      String title, String artist, String album) {
    final out = <List<int>>[
      utf8.encode('TITLE=$title'),
      utf8.encode('ARTIST=$artist'),
    ];
    if (album.isNotEmpty) out.add(utf8.encode('ALBUM=$album'));
    return out;
  }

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

  // ---------------------------------------------------------------- M4A / MP4

  static Future<_Plan?> _mp4Plan(
    RandomAccessFile rf,
    int len,
    String title,
    String artist,
    String album,
  ) async {
    final moov = await _findTopAtom(rf, len, 'moov'.codeUnits);
    if (moov == null) return null;
    // moov 后面还跟着大段数据（通常是 mdat，faststart 反过来）：
    // 变大后必须把 stco / co64 的绝对偏移整体后移 delta，否则全曲错位。
    final needShift = len - moov.end > 4096;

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
    if (metaBytes.length < 12) return null; // meta 前 4 字节是 version/flags
    final metaAtoms = _atoms(metaBytes, 12, metaBytes.length);
    final ilstAtom = _first(metaAtoms, 'ilst'.codeUnits);
    if (ilstAtom == null) return null;

    final ilstBytes = metaBytes.sublist(ilstAtom.start, ilstAtom.end);
    final ilstAtoms = _atoms(ilstBytes, 8, ilstBytes.length);
    final nam = <int>[0xA9, 0x6E, 0x61, 0x6D]; // ©nam
    final art = <int>[0xA9, 0x41, 0x52, 0x54]; // ©ART
    final alb = <int>[0xA9, 0x61, 0x6C, 0x62]; // ©alb

    final newIlstContent = <int>[];
    for (final a in ilstAtoms) {
      final isText = _eq(a.type, nam) ||
          _eq(a.type, art) ||
          (album.isNotEmpty && _eq(a.type, alb));
      // covr / ©lyr 等其它 atom 一律原样保留，封面不增不删不换。
      if (isText) continue;
      newIlstContent.addAll(ilstBytes.sublist(a.start, a.end));
    }
    newIlstContent.addAll(_wrap(nam, _mp4TextData(utf8.encode(title))));
    newIlstContent.addAll(_wrap(art, _mp4TextData(utf8.encode(artist))));
    if (album.isNotEmpty) {
      newIlstContent.addAll(_wrap(alb, _mp4TextData(utf8.encode(album))));
    }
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
    var newMoov = _wrap('moov'.codeUnits, newMoovContent);

    if (needShift) {
      final delta = newMoov.length - moovBytes.length;
      if (delta > 0) {
        final shifted = _shiftChunkOffsets(newMoov, delta);
        if (shifted == null) return null; // 没找到 stco/co64，宁可不写
        newMoov = shifted;
      }
    }

    return _Plan(newMoov, moov.end, moov.start);
  }

  static List<int> _mp4TextData(List<int> body) => _wrap(
      'data'.codeUnits,
      <int>[
        0, 0, 0, 0,
        0, 0, 0, 1, // type = UTF-8
        0, 0, 0, 0,
        ...body,
      ]);

  /// 递归遍历新 moov，把 stco/co64 里的绝对 chunk offset 全部 +delta。
  /// 返回 null 表示一条都没找到（结构不认识，放弃写入更安全）。
  static List<int>? _shiftChunkOffsets(List<int> bytes, int delta) {
    var found = 0;
    List<int> walk(List<int> b, int start, int end) {
      final out = <int>[];
      var p = start;
      while (p + 8 <= end) {
        var size = _be32(b, p);
        var header = 8;
        if (size == 1) {
          if (p + 16 > end) break;
          size = _be64(b, p + 8);
          header = 16;
        } else if (size == 0) {
          size = end - p;
        }
        if (size < header || p + size > end) break;
        final type = b.sublist(p + 4, p + 8);
        // 64 位 atom 头（largesize）不参与重建，原样搬走更安全。
        if (header == 16) {
          out.addAll(b.sublist(p, p + size));
          p += size;
          continue;
        }
        final contentStart = p + header;
        final isStco = _eq(type, 'stco'.codeUnits);
        final isCo64 = _eq(type, 'co64'.codeUnits);
        if (isStco || isCo64) {
          found++;
          final step = isStco ? 4 : 8;
          final first = contentStart + 8; // version/flags + entry_count
          final patched = <int>[...b.sublist(p, first)];
          var q = first;
          while (q + step <= p + size) {
            final old = step == 4
                ? _be32(b, q)
                : ((_be32(b, q) << 32) | _be32(b, q + 4));
            final nv = old + delta;
            if (step == 4) {
              patched.addAll(_be32b(nv & 0xFFFFFFFF));
            } else {
              patched.addAll(<int>[
                (nv >> 56) & 0xFF,
                (nv >> 48) & 0xFF,
                (nv >> 40) & 0xFF,
                (nv >> 32) & 0xFF,
                (nv >> 24) & 0xFF,
                (nv >> 16) & 0xFF,
                (nv >> 8) & 0xFF,
                nv & 0xFF,
              ]);
            }
            q += step;
          }
          patched.addAll(b.sublist(q, p + size));
          out.addAll(<int>[
            ..._be32b(patched.length),
            ...type,
            ...patched.sublist(8),
          ]);
        } else if (_isContainer(type)) {
          final inner = walk(b, contentStart, p + size);
          out.addAll(<int>[
            ..._be32b(inner.length + 8),
            ...type,
            ...inner,
          ]);
        } else {
          out.addAll(b.sublist(p, p + size));
        }
        p += size;
      }
      return out;
    }

    final rebuilt = walk(bytes, 0, bytes.length);
    if (found == 0) return null;
    return rebuilt;
  }

  static bool _isContainer(List<int> t) {
    const names = <String>[
      'moov', 'trak', 'mdia', 'minf', 'stbl', 'edts', 'dinf', 'udta',
    ];
    final s = String.fromCharCodes(t);
    return names.contains(s);
  }

  static Future<_Atom?> _findTopAtom(
    RandomAccessFile rf,
    int len,
    List<int> type,
  ) async {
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

  static Future<void> _replaceAtomically(File src, String tmpPath) async {
    final bak = File('${src.path}.tagbak');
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

class _Flags {
  final bool title;
  final bool artist;
  final bool album;
  const _Flags(this.title, this.artist, this.album);
}

class _Plan {
  /// 拼在临时文件里的新头部字节（ID3 tag / FLAC metadata / 新 moov）。
  final List<int> header;

  /// 写完 header 后，从原文件这个偏移继续复制到末尾。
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
