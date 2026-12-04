package com.mellow.music.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.view.KeyEvent

/**
 * 系统与蓝牙耳机媒体按键广播接收器
 * 将系统分发的 ACTION_MEDIA_BUTTON 事件转发至 MellowPlaybackService 处理
 */
class MellowMediaButtonReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != Intent.ACTION_MEDIA_BUTTON) return

        val keyEvent: KeyEvent? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT, KeyEvent::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT)
        }

        if (keyEvent == null || keyEvent.action != KeyEvent.ACTION_DOWN) return

        val activeService = MellowPlaybackService.activeInstance
        if (activeService != null) {
            activeService.handleMediaKeyEvent(keyEvent)
            return
        }

        val serviceIntent = Intent(context, MellowPlaybackService::class.java).apply {
            action = Intent.ACTION_MEDIA_BUTTON
            putExtra(Intent.EXTRA_KEY_EVENT, keyEvent)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                putExtra(MellowPlaybackService.EXTRA_STARTED_FOREGROUND, true)
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(serviceIntent)
            } else {
                context.startService(serviceIntent)
            }
        } catch (_: Throwable) {
            // 后台启动受限时忽略，避免抛出 ForegroundServiceStartNotAllowedException
        }
    }
}
