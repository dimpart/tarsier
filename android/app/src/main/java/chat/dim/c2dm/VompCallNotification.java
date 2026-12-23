package chat.dim.c2dm;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.media.AudioAttributes;
import android.net.Uri;
import android.os.Build;

import androidx.core.app.NotificationCompat;
import androidx.core.app.NotificationManagerCompat;

import java.util.Map;

import chat.dim.tarsier.MainActivity;
import chat.dim.tarsier.R;
import chat.dim.utils.Log;

/// Offline incoming call notifications delivered through FCM data messages.
///
/// The server pushes the VoMP routing fields in plaintext:
///   app=chat.dim.telecon, mod=vomp, act=dial|..., meeting=...
/// 'dial' shows a heads-up incoming call notification with Accept/Reject
/// actions; any other act for the same meeting (cancel, accept on another
/// device, reject, timeout, ...) removes the notification. The 45s ringing
/// timeout is also enforced locally from the dial's 'time' field.
class VompCallNotification {

    static final String APP_ID = "chat.dim.telecon";
    static final String MODULE_ID = "vomp";
    static final String ACT_DIAL = "dial";

    static final String REJECT_ACTION = "chat.dim.c2dm.action.VOMP_CALL_REJECT";
    static final String TIMEOUT_ACTION = "chat.dim.c2dm.action.VOMP_CALL_TIMEOUT";

    static final String EXTRA_MEETING = "meeting";
    static final String EXTRA_EXPIRES_AT = "expires_at";

    private static final String CHANNEL_ID = "vomp_incoming_call";
    private static final String PREFS_NAME = "vomp_call";
    private static final String KEY_EXPIRES_PREFIX = "expires:";

    /// Same ringing timeout as the in-app CallController.
    private static final long RINGING_TIMEOUT_MS = 45_000L;

    /// Same vibration pattern as the in-app CallRinger: one ring cycle.
    private static final long[] VIBRATION_PATTERN = {0, 320, 120, 320, 1640};

    static void handleData(Context context, Map<String, String> data) {
        if (data == null || data.isEmpty()) {
            return;
        }
        String app = trimToNull(data.get("app"));
        if (app != null && !APP_ID.equals(app)) {
            return;
        }
        String mod = trimToNull(data.get("mod"));
        if (mod != null && !MODULE_ID.equals(mod)) {
            return;
        }
        String meeting = trimToNull(data.get("meeting"));
        String act = trimToNull(data.get("act"));
        if (meeting == null || act == null) {
            Log.warning("ignore VoMP push without meeting/act: " + data);
            return;
        }
        if (ACT_DIAL.equals(act)) {
            if (PushCenter.isForeground()) {
                // The Flutter CallController handles the live VoMP dial while
                // the app is in the foreground; avoid showing a duplicate.
                Log.info("skip VoMP call notification while app is foreground: " + meeting);
                return;
            }
            showIncomingCall(context, data, meeting);
        } else {
            // A terminal VoMP signaling for this meeting: remove the alert.
            Log.info("cancel VoMP call notification: act=" + act + ", meeting=" + meeting);
            cancel(context, meeting);
        }
    }

    private static void showIncomingCall(Context context, Map<String, String> data, String meeting) {
        long now = System.currentTimeMillis();
        long dialTime = now;
        String rawTime = trimToNull(data.get("time"));
        if (rawTime != null) {
            try {
                dialTime = (long) (Double.parseDouble(rawTime) * 1000.0);
            } catch (NumberFormatException e) {
                Log.warning("invalid dial time: " + rawTime);
            }
        }
        long expiresAt = dialTime + RINGING_TIMEOUT_MS;
        long remaining = expiresAt - now;
        if (remaining <= 0) {
            Log.info("ignore expired VoMP dial push: meeting=" + meeting);
            cancel(context, meeting);
            return;
        }

        ensureChannel(context);
        NotificationManagerCompat manager = NotificationManagerCompat.from(context);
        if (!manager.areNotificationsEnabled()) {
            Log.warning("notifications are disabled, cannot show incoming call");
            return;
        }

        int id = notificationId(meeting);
        SharedPreferences prefs = prefs(context);
        prefs.edit().putLong(keyExpires(meeting), expiresAt).apply();

        Intent launch = new Intent(context, MainActivity.class);
        launch.setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        launch.putExtra(EXTRA_MEETING, meeting);
        int flags = PendingIntent.FLAG_UPDATE_CURRENT | immutableFlag();
        PendingIntent openIntent = PendingIntent.getActivity(context, id, launch, flags);

        Intent reject = new Intent(context, VompCallNotificationReceiver.class);
        reject.setAction(REJECT_ACTION);
        reject.putExtra(EXTRA_MEETING, meeting);
        reject.putExtra(EXTRA_EXPIRES_AT, expiresAt);
        PendingIntent rejectIntent = PendingIntent.getBroadcast(context, id, reject, flags);

        Intent timeout = new Intent(context, VompCallNotificationReceiver.class);
        timeout.setAction(TIMEOUT_ACTION);
        timeout.putExtra(EXTRA_MEETING, meeting);
        timeout.putExtra(EXTRA_EXPIRES_AT, expiresAt);
        PendingIntent timeoutIntent = PendingIntent.getBroadcast(context, id, timeout, flags);

        String name = trimToNull(data.get("name"));
        if (name == null) {
            name = trimToNull(data.get("sender"));
        }
        if (name == null) {
            name = "Incoming Call";
        }
        String callType = trimToNull(data.get("call_type"));
        String body = "video".equalsIgnoreCase(callType)
                ? "Incoming Video Call"
                : "Incoming Voice Call";

        Notification notification = new NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_vomp_call)
                .setContentTitle(name)
                .setContentText(body)
                .setCategory(NotificationCompat.CATEGORY_CALL)
                .setPriority(NotificationCompat.PRIORITY_MAX)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
                .setSound(ringtoneUri(context))
                .setVibrate(VIBRATION_PATTERN)
                .setOngoing(true)
                .setAutoCancel(false)
                .setOnlyAlertOnce(true)
                .setShowWhen(true)
                .setWhen(dialTime)
                .setTimeoutAfter(remaining)
                .setContentIntent(openIntent)
                .addAction(0, "Accept", openIntent)
                .addAction(0, "Reject", rejectIntent)
                .build();

        try {
            manager.notify(id, notification);
        } catch (SecurityException e) {
            Log.error("failed to post incoming call notification: " + e);
            return;
        }

        AlarmManager alarms = (AlarmManager) context.getSystemService(Context.ALARM_SERVICE);
        if (alarms != null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, expiresAt, timeoutIntent);
            } else {
                alarms.set(AlarmManager.RTC_WAKEUP, expiresAt, timeoutIntent);
            }
        }
        Log.info("show incoming call notification: id=" + id + ", meeting=" + meeting
                + ", title=" + name + ", remaining=" + remaining + "ms");
    }

    static void cancel(Context context, String meeting) {
        if (meeting == null || meeting.isEmpty()) {
            return;
        }
        prefs(context).edit().remove(keyExpires(meeting)).apply();
        NotificationManagerCompat.from(context).cancel(notificationId(meeting));
    }

    static void onReject(Context context, String meeting, long expiresAt) {
        if (meeting == null || meeting.isEmpty()) {
            return;
        }
        SharedPreferences prefs = prefs(context);
        String key = keyExpires(meeting);
        long current = prefs.getLong(key, -1L);
        if (current != -1L && current != expiresAt) {
            // A newer call reused the same meeting/notification ID.
            return;
        }
        prefs.edit().remove(key).apply();
        NotificationManagerCompat.from(context).cancel(notificationId(meeting));
    }

    static void onTimeout(Context context, String meeting, long expiresAt) {
        if (meeting == null || meeting.isEmpty()) {
            return;
        }
        SharedPreferences prefs = prefs(context);
        String key = keyExpires(meeting);
        if (prefs.getLong(key, -1L) != expiresAt) {
            // Expired timer of an older call (or already cancelled/resolved).
            return;
        }
        prefs.edit().remove(key).apply();
        Log.info("incoming call notification timed out: meeting=" + meeting);
        NotificationManagerCompat.from(context).cancel(notificationId(meeting));
    }

    private static void ensureChannel(Context context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return;
        }
        NotificationManager manager =
                (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
        if (manager == null || manager.getNotificationChannel(CHANNEL_ID) != null) {
            return;
        }
        NotificationChannel channel = new NotificationChannel(
                CHANNEL_ID, "Incoming voice calls", NotificationManager.IMPORTANCE_HIGH);
        channel.setDescription("Incoming voice call alerts");
        AudioAttributes attributes = new AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build();
        Uri sound = ringtoneUri(context);
        channel.setSound(sound, attributes);
        channel.enableVibration(true);
        channel.setVibrationPattern(VIBRATION_PATTERN);
        channel.setLockscreenVisibility(Notification.VISIBILITY_PUBLIC);
        manager.createNotificationChannel(channel);
    }

    private static Uri ringtoneUri(Context context) {
        return Uri.parse(ContentResolver.SCHEME_ANDROID_RESOURCE + "://"
                + context.getPackageName() + "/" + R.raw.ringtone_call);
    }

    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
    }

    private static String keyExpires(String meeting) {
        return KEY_EXPIRES_PREFIX + meeting;
    }

    private static int notificationId(String meeting) {
        int id = meeting.hashCode() & 0x7fffffff;
        return id == 0 ? 1 : id;
    }

    private static int immutableFlag() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            return PendingIntent.FLAG_IMMUTABLE;
        }
        return 0;
    }

    private static String trimToNull(String value) {
        if (value == null) {
            return null;
        }
        String trimmed = value.trim();
        return trimmed.isEmpty() ? null : trimmed;
    }

}