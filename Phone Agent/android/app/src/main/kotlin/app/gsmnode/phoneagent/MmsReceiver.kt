package app.gsmnode.phoneagent

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Base64

/// Receives incoming MMS notifications (WAP push, M-Notification.ind) and
/// records them for Dart as "mms" events. The PDU goes along as it is; Dart reads
/// the sender and subject out of it (lib/services/mms_notification.dart).
///
/// NOTE: Fetching the full MMS body + attachments from the carrier MMSC is a
/// separate download transaction (HTTP over the MMS APN) that a non-default SMS
/// app cannot reliably perform. So the arrival is reported without attachments;
/// the server treats this as `mms:received`. Full attachment download is a
/// documented on-device follow-up.
class MmsReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        val data = intent.getByteArrayExtra("data") ?: return
        EventStore.append(
            context, "incoming",
            mapOf(
                "type" to "mms",
                "pdu" to Base64.encodeToString(data, Base64.NO_WRAP),
                "timestamp" to System.currentTimeMillis(),
            )
        )
    }
}
