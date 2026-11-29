import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../data/repositories/settings_repository.dart';
import '../../services/kugou_api/kugou_api_client.dart';
import 'diagnostic_logger.dart';

/// 开机自启的「无人值守签到」。
///
/// BootReceiver 在 BOOT_COMPLETED 里落 `boot_pending_signin`（内容是开机
/// 时间戳 ms），并用 startForegroundService 冷唤醒 AudioPlaybackService；后者
/// 建的 headless FlutterEngine 跑的是默认入口（main → runBootstrap），所以本
/// 方法会在**用户没打开 App 的情况下**也被调用。前台服务保活，5 分钟等待与
/// 网络重试都撑得住，因此不需要 WorkManager / AlarmManager，也不碰播放栈。
///
/// 口径（每次开机都验，按日期去重，不按开机次数）：
///   1. 读标记，没有就退出（普通冷启动不跑）
///   2. 等到「开机后 5 分钟」（让 Keystore 里的 token 读完、网络就绪）
///   3. await isLoggedInWhenReady() → 未登录则跳过
///   4. 按服务器日期查 SettingsRepository 的已签集合（与 App 内签到日历
///      同一个 key，按 userid 隔离）→ 今天已领：SKIP，删标记
///   5. 没领：registerDevice → claimDayVip(day) → upgradeDayVip()
///      两步都成功（含 131001 今日已领取 / 20030 已升级）才写日期、删标记
///   6. 失败（无网）最多重试 3 次；20028 安全验证 → 记 NEED_VERIFY 等人工
///
/// 全程静默：不弹窗、不出声、不建 Provider 树；异常只落一行 [BOOT] 日志。
class BootStartupService {
  BootStartupService._();

  static const String _markerName = 'boot_pending_signin';
  static const Duration _settle = Duration(minutes: 5);
  static const int _maxAttempts = 3;
  static const Duration _retryGap = Duration(minutes: 2);

  static bool _running = false;

  static Future<void> maybeRun() async {
    if (_running) return;
    if (kIsWeb || !Platform.isAndroid) return;
    _running = true;
    final logger = DiagnosticLogger.instance;
    try {
      // init 幂等；runBootstrap 已调过，这里兜底保证日志一定落得下去。
      await logger.init();
      final dir = await getApplicationSupportDirectory();
      final marker = File('${dir.path}/$_markerName');
      if (!await marker.exists()) return;

      String raw = '';
      try {
        raw = await marker.readAsString();
      } catch (_) {}
      final bootAt = int.tryParse(raw.trim());
      final wait = bootAt == null
          ? Duration.zero
          : _settle -
              Duration(
                milliseconds:
                    DateTime.now().millisecondsSinceEpoch - bootAt,
              );
      if (wait > Duration.zero) {
        _log(logger, 'WAIT 开机后等待 ${wait.inSeconds}s 再验（前台服务保活）');
        await Future<void>.delayed(wait);
      }

      final api = KugouApiClient();
      if (!await api.isLoggedInWhenReady()) {
        _log(logger, 'SKIP 未登录 / 凭证未就绪，跳过签到');
        await _delete(marker);
        return;
      }

      final repo = SettingsRepository();
      final day = await _serverDay(api);
      final signed = await repo.getSignedDays();
      if (signed.contains(day)) {
        _log(logger, 'SKIP 今天($day)已领概念版会员，跳过签到');
        await _delete(marker);
        return;
      }

      _log(logger, 'CHECK day=$day 今天未领，开始签到');
      try {
        await api.registerDevice();
      } catch (e) {
        _log(logger, 'WARN registerDevice 失败（继续尝试签到）: $e');
      }

      for (var attempt = 1; attempt <= _maxAttempts; attempt++) {
        final result = await _signOnce(api, day);
        if (result == _SignResult.ok || result == _SignResult.already) {
          signed.add(day);
          await repo.setSignedDays(signed);
          _log(logger, 'DONE 开机签到成功 day=$day attempt=$attempt '
              '(${result == _SignResult.already ? '服务端今日已领取/已升级' : '新领取'})');
          await _delete(marker);
          return;
        }
        if (result == _SignResult.needVerify) {
          _log(logger, 'NEED_VERIFY 服务端要求安全验证(20028)，后台过不了验证；'
              '请打开 App 手动签到一次');
          await _delete(marker);
          return;
        }
        _log(logger, 'RETRY attempt=$attempt 失败(${result.name})，'
            '${_retryGap.inSeconds}s 后重试');
        if (attempt < _maxAttempts) {
          await Future<void>.delayed(_retryGap);
        }
      }
      _log(logger, 'FAIL 开机签到重试耗尽，保留标记，下次开机再试');
    } catch (e) {
      _log(logger, 'FAIL 开机签到异常: $e');
    } finally {
      _running = false;
    }
  }

  /// claim + upgrade 双签到，与 KugouProvider.manualSignIn 同一套接口/判定，
  /// 但不需要 UI、Provider、验证码弹窗。
  static Future<_SignResult> _signOnce(KugouApiClient api, String day) async {
    try {
      final claim = await api.claimDayVip(day);
      if (claim == null) return _SignResult.network;
      final claimStatus = claim['status'];
      final claimCode = claim['error_code'];
      final claimSsa = claim['ssaCode']?.toString() ?? '';
      if (claimCode == 20028 || (claimSsa.isNotEmpty && claimStatus != 1)) {
        return _SignResult.needVerify;
      }
      final claimAlready = claimCode == 131001;
      final claimOk = claimStatus == 1 || claimCode == 0;
      final claimMsg = claim['error_msg']?.toString() ??
          claim['msg']?.toString() ??
          '';
      if (!claimOk && !claimAlready &&
          !(claimMsg.contains('已领取') || claimMsg.contains('已领取过'))) {
        return _SignResult.failed;
      }

      final upgrade = await api.upgradeDayVip();
      if (upgrade == null) return _SignResult.network;
      final uStatus = upgrade['status'] as int?;
      final uCode = upgrade['error_code'] as int?;
      final uMsg = upgrade['error_msg']?.toString() ??
          upgrade['msg']?.toString() ??
          '';
      final uSsa = upgrade['ssaCode']?.toString() ?? '';
      if (uCode == 20028 || uSsa.isNotEmpty) return _SignResult.needVerify;
      final uAlready = uCode == 20030 ||
          uCode == 131001 ||
          uMsg.contains('已升级') ||
          uMsg.contains('已领取');
      if (uStatus == 1 || uCode == 0 || uAlready) {
        return claimOk ? _SignResult.ok : _SignResult.already;
      }
      return _SignResult.failed;
    } catch (e) {
      return _SignResult.network;
    }
  }

  /// 与 manualSignIn 一致：优先服务器时间，失败降级本地时间。
  static Future<String> _serverDay(KugouApiClient api) async {
    int? ts;
    try {
      final now = await api.getServerNow();
      ts = (now?['data'] as Map?)?['timestamp'] as int? ??
          now?['timestamp'] as int?;
    } catch (_) {}
    final d = (ts != null && ts > 0)
        ? DateTime.fromMillisecondsSinceEpoch(ts * 1000)
        : DateTime.now();
    return '${d.year}-${d.month.toString().padLeft(2, '0')}-'
        '${d.day.toString().padLeft(2, '0')}';
  }

  static void _log(DiagnosticLogger logger, String msg) {
    logger.i('[BOOT] $msg');
    unawaited(logger.flush());
  }

  static Future<void> _delete(File f) async {
    try {
      await f.delete();
    } catch (_) {}
  }
}

enum _SignResult { ok, already, needVerify, network, failed }
