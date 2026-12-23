package chat.dim.c2dm;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/// Handles the notification actions that must work without opening the app:
/// Reject (dismiss only) and the local 45s ringing timeout.
public class VompCallNotificationReceiver extends BroadcastReceiver {

    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent == null) {
            return;
        }
        String action = intent.getAction();
        String meeting = intent.getStringExtra(VompCallNotification.EXTRA_MEETING);
        long expiresAt = intent.getLongExtra(VompCallNotification.EXTRA_EXPIRES_AT, -1L);
        if (VompCallNotification.REJECT_ACTION.equals(action)) {
            VompCallNotification.onReject(context, meeting, expiresAt);
        } else if (VompCallNotification.TIMEOUT_ACTION.equals(action)) {
            VompCallNotification.onTimeout(context, meeting, expiresAt);
        }
    }

}