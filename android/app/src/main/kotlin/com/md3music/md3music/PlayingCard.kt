@file:OptIn(UnstableApi::class)
@file:SuppressLint("UnsafeOptInUsageError")

package com.md3music.md3music

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.media3.common.util.UnstableApi
import androidx.media3.session.DefaultMediaNotificationProvider

/**
 * 「正在播放」冷启动占位面板（酷狗概念版形态：空面板 → 点 ▷ → 完整卡）。
 *
 * 背景（2026-11-29 真机日志实锤）：开机 BOOT_COMPLETED 时外置 SD 尚未挂载，
 * `/storage/F8AA-1804/.../人造神-丁程鑫.flac` ENOENT → Source error →
 * `request.canceled`，media3 拿不到有效媒体项，`MediaNotificationManager` 不生成
 * now-playing 卡。此时 AudioPlaybackService 只发 IMPORTANCE_MIN 的静默保活通知，
 * 下拉通知栏是空的。
 *
 * 本类**完全绕开 media3 是否给卡**：
 * - 在系统里那个叫「正在播放」的渠道（media3 的 DEFAULT_CHANNEL_ID）自己 notify 一张卡；
 * - 开机先发「空面板」（无封面、无歌名，只有 词/⏮/▷/⏭/♡，暂停态）；
 * - 点 ▷ 在**同一通知 id** 上原地换成带封面 + 歌名 + 歌手的完整卡；
 * - 完整卡用的正是 [DefaultMediaNotificationProvider.DEFAULT_NOTIFICATION_ID]，
 *   之后 media3 若自己出卡会覆盖同一 id，永远不叠两张。
 *
 * 前台服务通知（AudioPlaybackService.NOTIFICATION_ID = 1002，静默保活）一行不动，
 * 5 分钟无人值守签到仍靠它保活。全程不调用 play()，不出声。
 */
object PlayingCard {

    private const val TAG = "PlayingCard"

    /** 打开 App 时补卡用；service 侧按通知 id 判重，已有卡就直接跳过。 */
    const val ACTION_ENSURE = "com.md3music.md3music.ACTION_ENSURE_PLAYING_CARD"

    /** 空面板上 ▷ 的动作：换成完整卡 + 让 Dart 重新拉一次歌曲（仍暂停）。 */
    const val ACTION_LAZY_PLAY = "com.md3music.md3music.ACTION_LAZY_PLAY"

    private const val EXTRA_PLACEHOLDER = "md3_playing_placeholder"
    private const val CHANNEL_NAME = "正在播放"

    // 与现有 servicePendingIntent(0..5) 错开，互不覆盖。
    private const val REQ_LYRIC = 21
    private const val REQ_PREV = 22
    private const val REQ_PLAY = 23
    private const val REQ_NEXT = 24
    private const val REQ_FAV = 25
    private const val REQ_OPEN = 26
    private const val REQ_ENSURE = 27

    /** 与 media3 共用渠道 id：已存在（系统里显示「正在播放」）就沿用，不强改名字。 */
    fun channelId(ctx: Context): String {
        val id = DefaultMediaNotificationProvider.DEFAULT_CHANNEL_ID
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = ctx.getSystemService(NotificationManager::class.java)
            if (nm.getNotificationChannel(id) == null) {
                try {
                    nm.createNotificationChannel(
                        NotificationChannel(
                            id,
                            CHANNEL_NAME,
                            NotificationManager.IMPORTANCE_LOW
                        ).apply {
                            description = "播放面板（暂停态占位 / 点播放后显示歌曲）"
                            setShowBadge(false)
                            lockscreenVisibility = NotificationCompat.VISIBILITY_PUBLIC
                            setSound(null, null)
                            enableVibration(false)
                        }
                    )
                } catch (t: Throwable) {
                    Log.w(TAG, "create channel failed: ${t.message}")
                }
            }
        }
        return id
    }

    /** 与 media3 共用通知 id：空面板 → 完整卡是原地替换，media3 接管也是覆盖。 */
    private val cardId: Int
        get() = DefaultMediaNotificationProvider.DEFAULT_NOTIFICATION_ID

    /**
     * 「打开应用也弹这个通知（如果没有）」的判重：
     * 只要「正在播放」渠道下已有这张 id 的卡（我们的空面板 / 我们的完整卡 /
     * media3 自动卡），就不再补，绝不叠两张。
     */
    fun needsPlaceholder(ctx: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        return try {
            val nm = ctx.getSystemService(NotificationManager::class.java)
            val cid = channelId(ctx)
            nm.activeNotifications.none { n ->
                n.id == cardId &&
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                    n.notification?.channelId == cid
            }
        } catch (t: Throwable) {
            Log.w(TAG, "needsPlaceholder failed: ${t.message}")
            true
        }
    }

    private fun pi(ctx: Context, req: Int, action: String): PendingIntent =
        PendingIntent.getService(
            ctx,
            req,
            Intent(ctx, AudioPlaybackService::class.java).setAction(action),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

    private fun openPi(ctx: Context): PendingIntent =
        PendingIntent.getActivity(
            ctx,
            REQ_OPEN,
            ctx.packageManager.getLaunchIntentForPackage(ctx.packageName),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

    private fun actions(builder: NotificationCompat.Builder, ctx: Context) {
        // 顺序对齐酷狗概念版：词 / ⏮ / ▷ / ⏭ / ♡
        builder.addAction(
            android.R.drawable.ic_menu_edit,
            "词",
            pi(ctx, REQ_LYRIC, AudioPlaybackService.ACTION_TOGGLE_DESKTOP_LYRIC)
        )
        builder.addAction(
            android.R.drawable.ic_media_previous,
            "上一首",
            pi(ctx, REQ_PREV, AudioPlaybackService.ACTION_PREV)
        )
        builder.addAction(
            android.R.drawable.ic_media_play,
            "播放",
            pi(ctx, REQ_PLAY, ACTION_LAZY_PLAY)
        )
        builder.addAction(
            android.R.drawable.ic_media_next,
            "下一首",
            pi(ctx, REQ_NEXT, AudioPlaybackService.ACTION_NEXT)
        )
        builder.addAction(
            android.R.drawable.btn_star,
            "收藏",
            pi(ctx, REQ_FAV, AudioPlaybackService.ACTION_TOGGLE_FAVORITE)
        )
        // androidx.media:media:1.6.0 提供；全限定避免与 core 的 NotificationCompat 同名冲突
        builder.setStyle(
            androidx.media.app.NotificationCompat.MediaStyle()
                .setShowActionsInCompactView(1, 2, 3)
        )
    }

    private fun base(ctx: Context): NotificationCompat.Builder =
        NotificationCompat.Builder(ctx, channelId(ctx))
            .setSmallIcon(R.drawable.ic_launcher_monochrome)
            .setContentIntent(openPi(ctx))
            .setOngoing(false)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setSilent(true)
            .setCategory(Notification.CATEGORY_TRANSPORT)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setPriority(NotificationCompat.PRIORITY_LOW)

    /** 图一：空面板——无封面、无歌名，暂停态，点 ▷ 才去拉歌曲。 */
    fun placeholder(ctx: Context): Notification {
        val b = base(ctx)
            .setContentTitle("")
            .setContentText("")
            .setExtras(Bundle().apply { putBoolean(EXTRA_PLACEHOLDER, true) })
        actions(b, ctx)
        return b.build()
    }

    /** 图二：完整卡——封面 + 歌名 + 歌手，仍是暂停态（按钮是 ▷，不是 ⏸）。 */
    fun fullCard(ctx: Context, title: String, artist: String, art: Bitmap?): Notification {
        val b = base(ctx)
            .setContentTitle(if (title.isEmpty()) "MD3Music" else title)
            .setContentText(artist)
            .setExtras(Bundle().apply { putBoolean(EXTRA_PLACEHOLDER, false) })
        if (art != null && !art.isRecycled) b.setLargeIcon(art)
        actions(b, ctx)
        return b.build()
    }

    private fun notify(ctx: Context, n: Notification, what: String) {
        try {
            ctx.getSystemService(NotificationManager::class.java).notify(cardId, n)
            RingLog.i(TAG, "$what id=$cardId channel=${channelId(ctx)}")
        } catch (t: Throwable) {
            // 未授予 POST_NOTIFICATIONS / 渠道被 ROM 降权时只留痕，不影响开机流程
            Log.w(TAG, "$what failed: ${t.javaClass.simpleName}: ${t.message}")
        }
    }

    fun showPlaceholder(ctx: Context) = notify(ctx, placeholder(ctx), "PLACEHOLDER 空面板已弹")

    fun showFullCard(ctx: Context, title: String, artist: String, art: Bitmap?) =
        notify(ctx, fullCard(ctx, title, artist, art), "FULL_CARD 已换完整卡")

    /** MainActivity.onResume 调：没有卡才补，补卡本身不派发任何 play 命令。 */
    fun requestEnsure(ctx: Context) {
        val i = Intent(ctx, AudioPlaybackService::class.java).setAction(ACTION_ENSURE)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            ctx.startForegroundService(i)
        } else {
            ctx.startService(i)
        }
    }
}
