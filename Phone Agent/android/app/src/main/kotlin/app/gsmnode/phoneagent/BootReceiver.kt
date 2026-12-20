package app.gsmnode.phoneagent

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

/// Brings the gateway back after a reboot or an app update, if the user had left
/// it running. Delivering the broadcast starts the process, and with it the Dart
/// loop (see GsmNodeApplication and GatewayService.resume); what remains is the
/// foreground service, without which Android would soon end the process again.
class BootReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED &&
            intent.action != Intent.ACTION_MY_PACKAGE_REPLACED
        ) return
        if (!EventStore.gatewayEnabled(context)) return
        try {
            GatewayForegroundService.start(context)
        } catch (e: RuntimeException) {
            Log.w("BootReceiver", "could not start the gateway service", e)
        }
    }
}
