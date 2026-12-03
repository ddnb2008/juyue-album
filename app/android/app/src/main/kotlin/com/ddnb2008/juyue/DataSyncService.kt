package com.ddnb2008.juyue

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder

/**
 * T4 dataSync 前台服务：跑活时挂低优先级通知保进程不被系统杀。
 * 通知静默（importance LOW），中文文案「相册整理中」。
 * 活结束调 stopService 即消失。
 */
class DataSyncService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            val notification = buildNotification()
            startForeground(NOTIFICATION_ID, notification)
            android.util.Log.i(TAG, "[dataSync-service] started")
        } catch (e: Exception) {
            // 降级不崩：通知/通道创建失败只记日志，不阻塞扫描。
            android.util.Log.w(TAG, "[dataSync-service] startForeground failed: ${e.message}")
            stopSelf()
        }
        // START_NOT_STICKY：进程被杀后服务随之终止，不自动复活。
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        android.util.Log.i(TAG, "[dataSync-service] stopped")
        super.onDestroy()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "相册整理",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "扫描与整理进行中时显示"
                    setShowBadge(false)
                    enableLights(false)
                    enableVibration(false)
                    setSound(null, null)
                }
                nm.createNotificationChannel(channel)
            }
        }
    }

    private fun buildNotification(): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle("相册整理中")
            .setContentText("正在扫描处理，完成前请勿关闭")
            .setSmallIcon(android.R.drawable.ic_menu_gallery)
            .setOngoing(true)
            .setPriority(Notification.PRIORITY_LOW)
            .build()
    }

    companion object {
        const val CHANNEL_ID = "data_sync_channel"
        const val NOTIFICATION_ID = 0xDA7A // "data" in leet
        const val TAG = "album-debug"
    }
}
