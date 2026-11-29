import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../providers/kugou_provider.dart';
import 'diagnostic_logger.dart';

/// 开机自启的「补签到」半边。
///
/// [BootReceiver] 在开机时往 filesDir 落一个标记文件并拉起播放栈（不出声）；
/// 用户解锁后第一次打开 App，首帧回调读走这个标记 → 检查当天有没有领到
/// 概念版会员 → 没领就跑一次 [KugouProvider.manualSignIn] → 结果写进诊断日志。
///
/// 为什么不放在开机 headless 里做：那一刻 token 还在 secure storage 异步读、
/// 网络未必就绪，且 KugouProvider 全套在无 UI 引擎里重建牵动太大。标记是
/// 普通文件（不碰 shared_preferences 的 Flutter 编码），原生写 / Dart 读零耦合。
///
/// 全程静默：任何异常只记一行 [BOOT] 日志，不弹窗、不打断启动。
class BootStartupService {
  BootStartupService._();

  static const String _markerName = 'boot_pending_signin';

  static Future<void> maybeRun(KugouProvider kugou) async {
    if (kIsWeb || !Platform.isAndroid) return;
    final logger = DiagnosticLogger.instance;
    try {
      // init 幂等；runBootstrap 已调过，这里兜底保证日志一定落得下去。
      await logger.init();
      final dir = await getApplicationSupportDirectory();
      final marker = File('${dir.path}/$_markerName');
      if (!await marker.exists()) return;
      // 先删再做事：签到失败也不反复弹/反复重试，下次开机由 BootReceiver 重落。
      try {
        await marker.delete();
      } catch (_) {}

      logger.i('[BOOT] 检测到开机标记，开始检查当天会员');
      await logger.flush();

      if (kugou.isTodayYouthVip) {
        logger.i('[BOOT] 今天已领概念版会员，跳过签到');
        await logger.flush();
        return;
      }

      final (ok, msg) = await kugou.manualSignIn();
      logger.i('[BOOT] 开机补签到结果 ok=$ok msg=$msg');
      await logger.flush();
    } catch (e) {
      logger.w('[BOOT] 开机补签到跳过: $e');
      await logger.flush();
    }
  }
}
