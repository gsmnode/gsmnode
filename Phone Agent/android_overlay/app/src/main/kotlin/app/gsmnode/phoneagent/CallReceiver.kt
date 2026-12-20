package app.gsmnode.phoneagent

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.telephony.TelephonyManager
import androidx.core.content.ContextCompat

/// Records incoming and outgoing call events for Dart, see EventStore.
///
/// Android reports call state as transitions (RINGING → OFFHOOK → IDLE), not
/// discrete events, so we keep a little state across broadcasts to classify each
/// call: an incoming call that reaches OFFHOOK was answered (→ "completed" on
/// hang-up), one that goes straight to IDLE was "missed". Outgoing calls are
/// caught via NEW_OUTGOING_CALL.
class CallReceiver : BroadcastReceiver() {

    companion object {
        // Cross-broadcast state (a single active call at a time).
        @Volatile private var lastState = TelephonyManager.CALL_STATE_IDLE
        @Volatile private var ringNumber: String? = null
        @Volatile private var outgoingNumber: String? = null
        @Volatile private var wasAnswered = false
        @Volatile private var startedAtMs = 0L
    }

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_NEW_OUTGOING_CALL -> {
                outgoingNumber = intent.getStringExtra(Intent.EXTRA_PHONE_NUMBER)
            }
            TelephonyManager.ACTION_PHONE_STATE_CHANGED -> handleState(context, intent)
        }
    }

    private fun handleState(context: Context, intent: Intent) {
        // With READ_CALL_LOG, Android 9+ announces every state twice, once with
        // the number and once without, in no guaranteed order. Only the former
        // will do: acting on the other would make this one look like a repeat.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
            !intent.hasExtra(TelephonyManager.EXTRA_INCOMING_NUMBER) &&
            ContextCompat.checkSelfPermission(
                context, Manifest.permission.READ_CALL_LOG
            ) == PackageManager.PERMISSION_GRANTED
        ) return

        val stateStr = intent.getStringExtra(TelephonyManager.EXTRA_STATE)
        val number = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER)
        val state = when (stateStr) {
            TelephonyManager.EXTRA_STATE_RINGING -> TelephonyManager.CALL_STATE_RINGING
            TelephonyManager.EXTRA_STATE_OFFHOOK -> TelephonyManager.CALL_STATE_OFFHOOK
            else -> TelephonyManager.CALL_STATE_IDLE
        }
        if (state == lastState) return

        when (state) {
            TelephonyManager.CALL_STATE_RINGING -> {
                // Empty when withheld; null would mean there is no incoming call.
                ringNumber = number ?: ""
                wasAnswered = false
                startedAtMs = System.currentTimeMillis()
                emit(context, number ?: "", "incoming", "ringing", null)
            }
            TelephonyManager.CALL_STATE_OFFHOOK -> {
                wasAnswered = true
                startedAtMs = System.currentTimeMillis()
                // An OFFHOOK not preceded by RINGING is the outgoing call connecting.
                if (lastState != TelephonyManager.CALL_STATE_RINGING && outgoingNumber != null) {
                    emit(context, outgoingNumber ?: "", "outgoing", "answered", null)
                }
            }
            TelephonyManager.CALL_STATE_IDLE -> {
                val durationSec = if (startedAtMs > 0)
                    ((System.currentTimeMillis() - startedAtMs) / 1000).toInt() else null
                when {
                    outgoingNumber != null -> {
                        emit(context, outgoingNumber!!, "outgoing", "completed", durationSec)
                    }
                    ringNumber != null && wasAnswered -> {
                        emit(context, ringNumber!!, "incoming", "completed", durationSec)
                    }
                    ringNumber != null -> {
                        emit(context, ringNumber!!, "incoming", "missed", null)
                    }
                }
                ringNumber = null
                outgoingNumber = null
                wasAnswered = false
                startedAtMs = 0L
            }
        }
        lastState = state
    }

    private fun emit(
        context: Context, number: String, direction: String, status: String, duration: Int?
    ) {
        val payload = HashMap<String, Any?>()
        payload["number"] = number
        payload["direction"] = direction
        payload["status"] = status
        payload["timestamp"] = System.currentTimeMillis()
        if (duration != null) payload["duration"] = duration
        EventStore.append(context, "call", payload)
    }
}
