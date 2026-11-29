import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 自选下载目录（复用仓里现成的 SAF 通道）。
///
/// 不画图块、不让用户输路径：直接调系统 ACTION_OPEN_DOCUMENT_TREE。
/// 首次手动下载时弹一次选择器，之后 treeUri 持久化，重启不用再选。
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

  /// 弹系统目录选择器；用户取消返回 null。
  Future<String?> pickFolder() async {
    try {
      final uri = await _ch.invokeMethod<String>('pickFolder');
      if (uri == null || uri.isEmpty) return null;
      final sp = await SharedPreferences.getInstance();
      await sp.setString(_key, uri);
      return uri;
    } on PlatformException catch (_) {
      // 系统没有 DocumentsUI / 当前没有 Activity（纯后台下载完成），
      // 静默跳过：这次仍落在私有目录，下次前台下载时会再弹一次。
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> clear() async {
    final sp = await SharedPreferences.getInstance();
    await sp.remove(_key);
  }

  /// 把已落盘的手动下载文件复制一份到自选目录。
  /// 没选过时先弹系统选择器；任何失败都静默，绝不拖垮下载流程。
  Future<void> exportFile(String srcPath) async {
    try {
      var uri = await treeUri;
      uri ??= await pickFolder();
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
