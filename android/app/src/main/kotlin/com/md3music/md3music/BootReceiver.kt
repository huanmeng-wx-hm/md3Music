package com.md3music.md3music

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.provider.Settings
import android.util.Log
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * 开机自启：每轮开机只处理一次 → 落诊断痕迹 → 冷唤醒播放栈（不出声）。
 *
 * 复用 [MediaButtonReceiver] 已在真机验证过的 startForegroundService 链路：
 * 发 ACTION_MEDIA_BUTTON + EXTRA_MEDIA_COMMAND="pause"，由 [AudioPlaybackService]
 * 按需创建 headless FlutterEngine 恢复播放栈。命令是 pause 而非 play，
 * 所以不会出声；BOOT_COMPLETED 是 Android 12+ 后台起前台服务的豁免场景之一。
 *
 * 「划掉通知卡片 / 划掉任务卡片后不再启动」由 [HANDLED] 去重保证：
 * 标记落在 filesDir（跨进程持久），补发广播与杀进程都冲不掉。
 *
 * 诊断痕迹写三处，导出日志里都能查：
 * - filesDir/diagnostic_logs/boot.log：DiagnosticExporter 遍历该目录全部文件，
 *   会自动收进 zip（导出器一行都不用改）；
 * - RingLog：进入 android.log 的「进程内环形日志」段（同进程打开 App 时可见）；
 * - logcat tag MD3Boot：进入 android.log 的 logcat 补充段。
 */
class BootReceiver : BroadcastReceiver() {
    companion object {
        private const val TAG = "MD3Boot"
        private const val HANDLED = "boot_handled.txt"
        private const val SIGNIN_MARKER = "boot_pending_signin"
        private val ACTIONS = setOf(
            Intent.ACTION_BOOT_COMPLETED,
            "android.intent.action.LOCKED_BOOT_COMPLETED",
            "android.intent.action.QUICKBOOT_POWERON",
            "com.htc.intent.action.QUICKBOOT_POWERON",
        )
    }

    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        if (action !in ACTIONS) return
        val ctx = context.applicationContext

        // Settings.Global.BOOT_COUNT 的常量在 SDK 里是 @hide，但字符串键可读。
        // 读不到时退化成 "0"：本轮只跑一次，之后补发一律吞掉（保守，绝不重复弹）。
        val bootId = try {
            Settings.Global.getString(ctx.contentResolver, "boot_count") ?: "0"
        } catch (_: Throwable) {
            "0"
        }

        val files = ctx.filesDir
        val handled = File(files, HANDLED)
        val last = try {
            handled.readText().trim()
        } catch (_: Throwable) {
            ""
        }
        if (last.isNotEmpty() && last == bootId) {
            bootLog(ctx, "SKIP 重复开机广播 action=$action bootId=$bootId（划走后不再启动）")
            return
        }
        try {
            handled.writeText(bootId)
        } catch (_: Throwable) {
        }

        bootLog(ctx, "HIT action=$action bootId=$bootId 首次处理")
        if (bootId == "0") {
            bootLog(ctx, "WARN boot_count 不可读，退化为「本轮一次性」，下次重启可能不重跑")
        }

        // 落「待签到」标记，内容写开机时间戳(ms)：冷唤醒拉起的 headless
        // FlutterEngine 会跑完整 main()，由 Dart 侧 BootStartupService 读走，
        // 据此等到「开机后 5 分钟」再验登录态 / 签到。前台服务保活撑得住等待。
        // 不在本广播里直接签到：token 还在 Keystore 异步读、网络未必就绪。
        try {
            File(files, SIGNIN_MARKER)
                .writeText(System.currentTimeMillis().toString())
            bootLog(ctx, "MARK 待签到标记已落（含开机时间戳）")
        } catch (e: Throwable) {
            bootLog(ctx, "WARN 待签到标记写入失败: ${e.javaClass.simpleName}")
        }

        // 复用线控冷唤醒链路，命令 pause → 拉起播放栈但不出声。
        try {
            val service = Intent(ctx, AudioPlaybackService::class.java).apply {
                this.action = AudioPlaybackService.ACTION_MEDIA_BUTTON
                putExtra(AudioPlaybackService.EXTRA_MEDIA_COMMAND, "pause")
                // 关键：借 repo 现成的「车机唤醒」口径放开 media3 会话创建。
                // AudioPlaybackService.kt:2037 在 createHeadlessEngineAndDispatch()
                // 里只按 wakeFromCarBind 调 setMediaSessionEnabled(true)；不传这个
                // extra 就是 false → headless 引擎不建会话 → now-playing 卡片不渲染
                // （2026-11-29 真机日志实锤：引擎/暂停都成了，唯独没卡片）。
                // 该车机标记全仓仅 3 处，全是「放开会话」，无车机专属副作用。
                putExtra(AudioPlaybackService.EXTRA_WAKE_ORIGIN, "car")
                // 开机先发「正在播放」空面板：SD 未挂载时不硬拉歌曲，点 ▷ 再重拉。
                putExtra(AudioPlaybackService.EXTRA_BOOT_PLACEHOLDER, true)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                ctx.startForegroundService(service)
            } else {
                ctx.startService(service)
            }
            bootLog(ctx, "DISPATCH pause 冷唤醒已派发（前台服务豁免：BOOT_COMPLETED）")
        } catch (e: Throwable) {
            bootLog(ctx, "FAIL 冷唤醒派发失败: ${e.javaClass.simpleName}: ${e.message}")
        }

        bootLog(ctx, "DONE 开机流程结束；导出日志搜 [BOOT] / boot.log / MD3Boot 可验")
    }

    /** 三处同时留痕，任何一处失败都不影响开机主流程。 */
    private fun bootLog(ctx: Context, msg: String) {
        val ts = SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.US).format(Date())
        val line = "$ts [BOOT] $msg\n"
        try {
            val dir = File(ctx.filesDir, "diagnostic_logs")
            dir.mkdirs()
            File(dir, "boot.log").appendText(line)
        } catch (_: Throwable) {
        }
        try {
            RingLog.i("Boot", msg)
        } catch (_: Throwable) {
        }
        Log.i(TAG, msg)
    }
}
