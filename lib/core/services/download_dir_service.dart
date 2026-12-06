import 'package:flutter/foundation.dart';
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
      // 选完立刻补一次持久化授权，别等重启后才发现 URI 只读。
      await _restorePermission(uri);
      return uri;
    } on PlatformException catch (e) {
      // 系统没有 DocumentsUI（部分 TV / 定制 ROM），静默跳过。
      debugPrint('[DownloadDir] pickFolder 不可用: ${e.message}');
      return null;
    } catch (e) {
      debugPrint('[DownloadDir] pickFolder 异常: $e');
      return null;
    }
  }

  /// ROM 不给 persistable 时，URI 仍会存进 SharedPreferences、设置页照样显示
  /// 「已设置」，但重启后写权限已经没了。这里补领一次；不支持的 ROM 记日志放行。
  Future<void> _restorePermission(String uri) async {
    try {
      await _ch.invokeMethod<bool>(
          'getPersistedUriPermission', <String, String>{'uri': uri});
    } catch (e) {
      debugPrint('[DownloadDir] 持久化授权补领失败（ROM 可能不支持）: $e');
    }
  }

  /// 恢复默认：清掉已选目录，之后只下载到应用私有目录。
  Future<void> clear() async {
    final sp = await SharedPreferences.getInstance();
    await sp.remove(_key);
  }

  /// 把已落盘的手动下载文件复制一份到自选目录。
  ///
  /// 返回：null = 没设自选目录（无需导出，不算失败）；true = 复制成功；
  /// false = 失败（详细原因已写 [DownloadDir] 日志，不再静默吞掉）。
  /// 没在设置里选过就**不弹选择器**；失败绝不拖垮下载本身。
  Future<bool?> exportFile(String srcPath) async {
    final String? uri;
    try {
      uri = await treeUri;
    } catch (e) {
      debugPrint('[DownloadDir] 读取目录设置失败: $e');
      return false;
    }
    if (uri == null || uri.isEmpty) return null;

    // 每次导出前补一次授权：重启后 persisted URI 可能已失效。
    await _restorePermission(uri);

    final name = _safeName(srcPath);
    try {
      final created = await _ch.invokeMethod<String>('copyToTree', <String, String>{
        'treeUri': uri,
        'srcPath': srcPath,
        'fileName': name,
      });
      if (created == null || created.isEmpty) {
        debugPrint('[DownloadDir] 导出未返回文档 URI: $name');
        return false;
      }
      debugPrint('[DownloadDir] 导出成功 $name -> $created');
      return true;
    } on PlatformException catch (e) {
      debugPrint('[DownloadDir] 导出失败 ${e.code}: ${e.message} / $name');
      return false;
    } catch (e) {
      debugPrint('[DownloadDir] 导出异常: $e / $name');
      return false;
    }
  }

  static String _safeName(String path) {
    final raw = path.split(RegExp(r'[/\\]')).last;
    final cleaned = raw.replaceAll(RegExp(r'[:\*\?"<>\|]'), '_').trim();
    return cleaned.isEmpty ? 'audio' : cleaned;
  }
}
