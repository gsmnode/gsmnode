package app.gsmnode.phoneagent

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.telephony.SmsMessage
import java.io.File

/// Receives SMS send/delivery outcomes from the PendingIntents created in
/// SmsBridge and records them for Dart, tagged with the message id so the
/// gateway loop can report Delivered / Failed to the API Server.
class SmsStatusReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        // The MMS stack is done with the PDU we composed for it.
        intent.getStringExtra("pduFile")?.let { File(context.cacheDir, it).delete() }

        val kind = intent.getStringExtra("kind") ?: return
        // For "sent": RESULT_OK means the radio accepted the message.
        // For "delivered" it is RESULT_OK whatever the report says; the actual
        // outcome is the status in its PDU, which Dart interprets.
        val format = intent.getStringExtra("format")
        val pduStatus = if (kind == "delivered") reportStatus(intent, format) else null

        EventStore.append(
            context, "status",
            mapOf(
                "messageId" to intent.getStringExtra("messageId"),
                "status" to kind,
                "success" to (resultCode == Activity.RESULT_OK),
                "pduStatus" to pduStatus,
                "format" to format,
                "recipient" to intent.getIntExtra("recipient", 0),
                "recipients" to intent.getIntExtra("recipients", 1),
                "part" to intent.getIntExtra("part", 0),
                "parts" to intent.getIntExtra("parts", 1),
            )
        )
    }

    private fun reportStatus(intent: Intent, format: String?): Int? {
        val pdu = intent.getByteArrayExtra("pdu") ?: return null
        return try {
            SmsMessage.createFromPdu(pdu, format)?.status
        } catch (e: RuntimeException) {
            null // unreadable, which Dart treats like a report without a PDU
        }
    }
}
