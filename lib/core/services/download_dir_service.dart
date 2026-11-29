import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 自选下载目录（复用仓里现成的 SAF 通道）。
///
/// 不画图块、不让用户输路径：由「设置 → 播放与音频 → 下载目录」主动调
/// 系统 ACTION_OPEN_DOCUMENT_TREE，选完 treeUri 持久化，重启不用再选。
/// 没设置过时**绝不自动弹窗** —— 下载只落应用私有目录，安静走完。
/// downloadSong() 的落盘逻辑一行没动，这里只是「下完再导出一份」。
class DownloadDirService {
  DownloadDirService._();
  static final DownloadDirService instance = DownloadDirService._();

  static const String _channel = 'com.md3music.md3music/folder_picker';
  static const String _key = 'settings_custom_download_tree';

  final MethodChannel _ch = const MethodChannel(_channel);

  Future<String?> get treeUri async {
    final sp = await SharedPreferences.getInstance();
    return sp.getString(_key);
  }

  /// 弹系统目录选择器；用户取消返回 null（此时保持原有选择，不清空）。
  Future<String?> pickFolder() async {
    try {
      final uri = await _ch.invokeMethod<String>('pickFolder');
      if (uri == null || uri.isEmpty) return null;
      final sp = await SharedPreferences.getInstance();
      await sp.setString(_key, uri);
      return uri;
    } on PlatformException catch (_) {
      // 系统没有 DocumentsUI（部分 TV / 定制 ROM），静默跳过。
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 恢复默认：清掉已选目录，之后只下载到应用私有目录。
  Future<void> clear() async {
    final sp = await SharedPreferences.getInstance();
    await sp.remove(_key);
  }

  /// 把已落盘的手动下载文件复制一份到自选目录。
  /// 没在设置里选过就直接返回，**不弹选择器**；任何失败都静默，绝不拖垮下载。
  Future<void> exportFile(String srcPath) async {
    try {
      final uri = await treeUri;
      if (uri == null || uri.isEmpty) return;

      final name = _safeName(srcPath);
      await _ch.invokeMethod<String>('copyToTree', <String, String>{
        'treeUri': uri,
        'srcPath': srcPath,
        'fileName': name,
      });
    } catch (_) {}
  }

  static String _safeName(String path) {
    final raw = path.split(RegExp(r'[/\\]')).last;
    final cleaned = raw.replaceAll(RegExp(r'[:\*\?"<>\|]'), '_').trim();
    return cleaned.isEmpty ? 'audio' : cleaned;
  }
}
