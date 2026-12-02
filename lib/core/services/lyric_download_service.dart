import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../data/models/song.dart';
import '../../services/kugou_api/kugou_api_client.dart';
import '../utils/enhanced_lrc_encoder.dart';
import '../utils/lyric_tag_writer.dart';
import 'online_download_service.dart';

class LyricSaveResult {
  final bool ok;
  final String message;
  final String path;
  const LyricSaveResult(this.ok, this.message, this.path);
}

class LyricEmbedOutcome {
  final int embedded;
  final int sidecar;
  final int failed;
  final List<String> details;
  const LyricEmbedOutcome(
    this.embedded,
    this.sidecar,
    this.failed,
    this.details,
  );

  String get message {
    final buf = StringBuffer();
    if (embedded > 0) buf.write('嵌入 $embedded 个');
    if (sidecar > 0) {
      if (buf.isNotEmpty) buf.write('；');
      buf.write('外挂 $sidecar 个');
    }
    if (failed > 0) {
      if (buf.isNotEmpty) buf.write('；');
      buf.write('失败 $failed 个');
    }
    if (buf.isEmpty) buf.write('没有改动任何歌曲');
    buf.write('（原歌词文件保留）');
    return buf.toString();
  }
}

/// 歌词下载 / 本地歌词库 / 分享 / 嵌入调度。
///
/// 新下载的落盘位置：**外置 cache 区**独立夹子 ——
/// /storage/emulated/0/Android/data/<applicationId>/cache/md3_lyrics，
/// 走 getExternalCacheDirectories()，系统「清除缓存」直接清得掉。
/// 包名由系统带出，不写死；**不混进 md3_cache**，免得 App 内「清除自动缓存」
/// 把用户特意下载的歌词顺手删了。
/// 旧版写在 files/md3_lyrics 的歌词：不删、不迁、不写，只作为「已下载歌词」
/// 页的兼容读源（rows() 两处都扫，同名以新夹子为准）。
/// 一首歌只有一个歌词文件，文件名不带音质标记。
class LyricDownloadService {
  LyricDownloadService._();
  static final LyricDownloadService instance = LyricDownloadService._();

  static const String dirName = 'md3_lyrics';

  /// 与已下载页共用同一个刷新信号，下载/删除后立刻重列。
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// 新写入一律进系统认得是缓存的外置 cache 区。
  Future<Directory> _ensureDir() async {
    final caches = await getExternalCacheDirectories();
    final base = (caches != null && caches.isNotEmpty)
        ? caches.first
        : await getTemporaryDirectory();
    final dir = Directory('${base.path}${Platform.pathSeparator}$dirName');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 旧版 files 区目录：只读兼容，不删不写。
  static Future<String> legacyDirPath() async {
    final ext = await getExternalStorageDirectory();
    final base = ext ?? await getApplicationDocumentsDirectory();
    return '${base.path}${Platform.pathSeparator}$dirName';
  }

  /// 给「三个文件夹」展示用：指向新缓存夹子。
  static Future<String> lyricDirPath() async {
    final caches = await getExternalCacheDirectories();
    final base = (caches != null && caches.isNotEmpty)
        ? caches.first
        : await getTemporaryDirectory();
    return '${base.path}${Platform.pathSeparator}$dirName';
  }

  static String cleanName(String s) => s
      .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]'), '_')
      .trim()
      .replaceAll(RegExp(r'\.+$'), '');

  /// 「歌曲名 - 歌手.lrc」，不带 [HQ]/[SQ] 这类音质标记。
  static String stemOf(String title, String artist) {
    final t = cleanName(title.isEmpty ? '未知歌曲' : title);
    final a = cleanName(artist.isEmpty ? '未知歌手' : artist);
    var base = '$t - $a';
    if (base.runes.length > 70) {
      base = String.fromCharCodes(base.runes.take(70)).trim();
    }
    return base;
  }

  /// 从音频/歌词文件名反推归一化 stem：去扩展名、去 (2)、去 [音质]。
  static String normalizeStem(String name) {
    final dot = name.lastIndexOf('.');
    var s = dot > 0 ? name.substring(0, dot) : name;
    s = s.replaceAll(RegExp(r' \(\d+\)$'), '');
    s = s.replaceAll(RegExp(r' \[[^\]]+\]$'), '');
    return s.trim();
  }

  /// 图1「歌词」按钮：拉在线歌词 → 合成增强 LRC → 落一份到 md3_lyrics。
  Future<LyricSaveResult> downloadAndSave(Song song) async {
    try {
      final result = await KugouApiClient().getLyricResult(
        song.id,
        songName: '${song.title} ${song.artist}'.trim(),
        fmt: 'lrc',
      );
      if (!result.isFound || result.lyric == null) {
        return const LyricSaveResult(false, '没查到这首歌的歌词', '');
      }
      final lyric = result.lyric!;
      final text = EnhancedLrcEncoder.build(
        lyric: lyric,
        title: song.title,
        artist: song.artist,
      );
      if (text.trim().isEmpty) {
        return const LyricSaveResult(false, '查到的歌词是空的', '');
      }
      final dir = await _ensureDir();
      final file = File(
          '${dir.path}${Platform.pathSeparator}${stemOf(song.title, song.artist)}.lrc');
      await file.writeAsString(text, flush: true);
      revision.value++;
      final hasTrans = (lyric.translatedContent ?? '').trim().isNotEmpty;
      final hasRoma = (lyric.romaContent ?? '').trim().isNotEmpty;
      final krc = (lyric.decodedKrcContent ?? '').trim().isNotEmpty;
      final bits = <String>[
        krc ? '尖括号逐字' : '行级',
        if (hasTrans) '翻译',
        if (hasRoma) '音译',
      ];
      return LyricSaveResult(
        true,
        '歌词已保存（${bits.join(' + ')}）',
        file.path,
      );
    } catch (_) {
      return const LyricSaveResult(false, '歌词下载失败，未写文件', '');
    }
  }

  /// 「已下载歌词」页的数据源：新缓存夹子优先，旧 files 夹子兼容读，同名去重。
  Future<List<Map<String, dynamic>>> rows() async {
    try {
      final out = <Map<String, dynamic>>[];
      final seen = <String>{};
      final dirs = <String>[(await _ensureDir()).path];
      try {
        dirs.add(await legacyDirPath());
      } catch (_) {}
      for (final d in dirs) {
        final dir = Directory(d);
        if (!await dir.exists()) continue;
        try {
          await for (final e in dir.list()) {
            if (e is! File) continue;
            final name = e.path.split(Platform.pathSeparator).last;
            if (!name.toLowerCase().endsWith('.lrc')) continue;
            // 新夹子里已有同一首歌时，旧夹子那份不再重复列一行。
            final key = name.toLowerCase();
            if (seen.contains(key)) continue;
            seen.add(key);
            final stem = name.substring(0, name.length - 4);
            final i = stem.lastIndexOf(' - ');
            final title = i > 0 ? stem.substring(0, i) : stem;
            final artist = i > 0 ? stem.substring(i + 3) : '';
            final stat = await e.stat();
            out.add(<String, dynamic>{
              'path': e.path,
              'name': name,
              'stem': stem,
              'title': title,
              'artist': artist,
              'size': stat.size,
              'modified': stat.modified.millisecondsSinceEpoch,
            });
          }
        } catch (_) {}
      }
      out.sort((a, b) => (b['modified'] as int).compareTo(a['modified'] as int));
      return out;
    } catch (_) {
      return <Map<String, dynamic>>[];
    }
  }

  Future<int> deletePaths(Set<String> paths) async {
    var n = 0;
    for (final p in paths) {
      try {
        final f = File(p);
        if (await f.exists()) {
          await f.delete();
          n++;
        }
      } catch (_) {}
    }
    if (n > 0) revision.value++;
    return n;
  }

  Future<int> clearAll() async {
    final list = await rows();
    return deletePaths(list.map((r) => '${r['path']}').toSet());
  }

  /// 系统分享面板。
  Future<void> share(String path) async {
    final name = path.split(Platform.pathSeparator).last;
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(path)],
        subject: 'MD3Music 歌词',
        text: name,
      ),
    );
  }

  /// 在「已下载」与「播放缓存」两个目录里找同名音频（音质标记忽略）。
  Future<List<Map<String, dynamic>>> findMatchingSongs(String stem) async {
    final out = <Map<String, dynamic>>[];
    final seen = <String>{};
    final dirs = <String>[];
    try {
      dirs.add(await OnlineDownloadService.downloadDirPath());
      dirs.add(await OnlineDownloadService.cacheDirPath());
    } catch (_) {}
    for (final d in dirs) {
      final dir = Directory(d);
      if (!await dir.exists()) continue;
      try {
        await for (final e in dir.list()) {
          if (e is! File) continue;
          final name = e.path.split(Platform.pathSeparator).last;
          final lower = name.toLowerCase();
          const audioExt = <String>[
            '.mp3', '.flac', '.m4a', '.mp4', '.ogg', '.oga', '.opus', '.wav'
          ];
          if (!audioExt.any(lower.endsWith)) continue;
          if (normalizeStem(name).toLowerCase() != stem.toLowerCase()) continue;
          if (seen.contains(e.path)) continue;
          seen.add(e.path);
          final m = RegExp(r' \[([^\]]+)\]$').firstMatch(
              name.substring(0, name.lastIndexOf('.')));
          out.add(<String, dynamic>{
            'path': e.path,
            'name': name,
            'quality': m?.group(1) ?? '标准',
            'dir': d.endsWith('md3_cache') ? '播放缓存' : '已下载',
          });
        }
      } catch (_) {}
    }
    out.sort((a, b) => ('${a['name']}').compareTo('${b['name']}'));
    return out;
  }

  /// 把一份 .lrc 的内容嵌进选中的若干音频；原歌词文件与音频文件都保留。
  Future<LyricEmbedOutcome> embedInto(
    String lrcPath,
    List<String> audioPaths,
  ) async {
    String text;
    try {
      text = await File(lrcPath).readAsString();
    } catch (_) {
      return const LyricEmbedOutcome(0, 0, 0, <String>['歌词文件读不到']);
    }
    var embedded = 0;
    var sidecar = 0;
    var failed = 0;
    final details = <String>[];
    for (final p in audioPaths) {
      final r = await LyricTagWriter.embed(p, text);
      if (r.kind == LyricEmbedKind.embedded) {
        embedded++;
      } else if (r.kind == LyricEmbedKind.sidecar) {
        sidecar++;
      } else {
        failed++;
      }
      final name = p.split(Platform.pathSeparator).last;
      details.add('$name：${r.message}');
    }
    return LyricEmbedOutcome(embedded, sidecar, failed, details);
  }
}
