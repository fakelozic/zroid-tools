// Posts Tempo's notifications while the app is away, and handles their buttons.
//
// The app's Zig side (src/notify.zig) sets the alarms with AlarmManager when Tempo goes to the
// background: the end of a running session, and each reminder still due. It can't post them
// itself, because Android freezes a backgrounded app's process within seconds. An alarm starts
// this receiver (in a fresh process if need be) with what to show in the intent's extras.
//
// A reminder gets the in-app banner's two buttons, "+15 min" and "Done". This side doesn't touch
// Tempo's SQLite database: a second copy of SQLite in one process can corrupt it (sqlite.org,
// "How To Corrupt An SQLite Database File", 2.2.1). Each press is written as one line to
// files/actions.txt, and the app applies it when it next comes to the front
// (`State.applyActions`). "+15 min" also sets the next alarm here, so the reminder comes back
// even if Tempo isn't opened.
//
// On a locked phone this is only a notification: no full-screen intent, so Tempo itself never
// opens over the lock screen (that was tried, and wasn't wanted).
package io.github.fakelozic.tempo

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.util.Log
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.charset.StandardCharsets

class Alarm : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val index = intent.getIntExtra("index", -1)
        val due = intent.getLongExtra("due", 0)
        when (intent.action) {
            DONE -> {
                record(context, "done $index $due")
                cancel(context, intent)
            }
            SNOOZE -> {
                val next = System.currentTimeMillis() + SNOOZE_MS
                record(context, "snooze $index $due $next")
                cancel(context, intent)
                snooze(context, intent, next)
            }
            else -> post(context, intent)
        }
    }
}

private const val ALARM = "io.github.fakelozic.tempo.ALARM"
private const val DONE = "io.github.fakelozic.tempo.DONE"
private const val SNOOZE = "io.github.fakelozic.tempo.SNOOZE"
private const val SNOOZE_MS = 15 * 60_000L

/** Focus vermilion, the Paper theme's accent (src/theme.zig). */
private const val ACCENT = 0xFFC8401B.toInt()

/** The alarm's id, which is also its notification's id. */
private fun idOf(intent: Intent) = intent.getIntExtra("id", 1)

private fun post(context: Context, intent: Intent) {
    val nm = context.getSystemService(NotificationManager::class.java) ?: return
    val channel = intent.getStringExtra("channel") ?: return
    if (nm.getNotificationChannel(channel) == null) return
    val reminder = intent.getIntExtra("index", -1) >= 0

    // A tap opens Tempo (or brings it back to the front).
    val open = Intent(Intent.ACTION_MAIN)
        .setClassName(context, "android.app.NativeActivity")
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED)
    val tap = PendingIntent.getActivity(
        context, 0, open,
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )

    val icon = Icon.createWithResource(context, iconId(context))
    val b = Notification.Builder(context, channel)
        .setSmallIcon(icon)
        .setColor(ACCENT)
        .setContentTitle(intent.getStringExtra("title"))
        .setContentText(intent.getStringExtra("text"))
        .setCategory(if (reminder) Notification.CATEGORY_REMINDER else Notification.CATEGORY_ALARM)
        .setWhen(System.currentTimeMillis())
        .setShowWhen(true)
        .setContentIntent(tap)
        .setAutoCancel(true)
    if (reminder) {
        b.addAction(Notification.Action.Builder(icon, "+15 min", button(context, intent, SNOOZE)).build())
        b.addAction(Notification.Action.Builder(icon, "Done", button(context, intent, DONE)).build())
    }
    nm.notify(idOf(intent), b.build())
}

/**
 * A button's broadcast back to this receiver, carrying the alarm's extras. Its action makes
 * it a different PendingIntent from the alarm's, though both use the notification's id.
 */
private fun button(context: Context, from: Intent, action: String): PendingIntent {
    val i = Intent(action).setClass(context, Alarm::class.java).putExtras(from)
    return PendingIntent.getBroadcast(
        context, idOf(from), i,
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )
}

/**
 * The same reminder again at `next`, under the same alarm as notify.zig sets (same action,
 * receiver and id), so the app's `clear` cancels it like the others.
 */
private fun snooze(context: Context, from: Intent, next: Long) {
    val am = context.getSystemService(AlarmManager::class.java) ?: return
    val i = Intent(ALARM).setClass(context, Alarm::class.java).putExtras(from).putExtra("due", next)
    val pi = PendingIntent.getBroadcast(
        context, idOf(from), i,
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )
    if (am.canScheduleExactAlarms()) am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, next, pi)
    else am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, next, pi)
}

private fun cancel(context: Context, intent: Intent) {
    context.getSystemService(NotificationManager::class.java)?.cancel(idOf(intent))
}

/**
 * One line for the app to apply (see `State.applyActions`). Appending is atomic for a line
 * this short; the app renames the file before reading it.
 */
private fun record(context: Context, line: String) {
    try {
        FileOutputStream(File(context.filesDir, "actions.txt"), true).use { it.write("$line\n".toByteArray(StandardCharsets.UTF_8)) }
    } catch (e: IOException) {
        Log.w("tempo", "notify: couldn't record $line", e)
    }
}

private fun iconId(context: Context) = context.resources.getIdentifier("icon_mono", "drawable", context.packageName)
