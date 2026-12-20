package app.gsmnode.phoneagent

import android.Manifest
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import android.telephony.SmsManager
import android.telephony.SubscriptionManager
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/// All SMS / MMS / call plumbing, bound to the **application** context and
/// registered on the cached engine rather than on an activity.
///
/// This is what lets the gateway keep routing after the app is closed. The
/// engine now outlives MainActivity (see GsmNodeApplication), so its channel
/// handlers must not capture an activity: a destroyed one would be leaked, and
/// sends issued through it are on borrowed time. Everything here goes through
/// the application context, which lives as long as the process does.
class SmsBridge(private val ctx: Context) {

    companion object {
        const val METHOD_CHANNEL = "app.gsmnode.phoneagent/sms"
        const val EVENT_CHANNEL = "app.gsmnode.phoneagent/events"
        const val STATUS_ACTION = "app.gsmnode.phoneagent.SMS_STATUS"

        // Outlives any activity, which is the point — an SMS arriving while the
        // app is closed still reaches the running Dart loop.
        private var eventSink: EventChannel.EventSink? = null

        /// Tells Dart that EventStore holds something new. Without a listener
        /// nothing is lost: Dart reads the store when it starts.
        fun signal() {
            // EventSink must be touched on the main thread.
            Handler(Looper.getMainLooper()).post { eventSink?.success(true) }
        }
    }

    fun attach(engine: FlutterEngine) {
        val messenger = engine.dartExecutor.binaryMessenger
        deleteOldPdus()

        MethodChannel(messenger, METHOD_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "sendSms" -> {
                    val phone = call.argument<String>("phone")
                    val message = call.argument<String>("message")
                    val simSlot = call.argument<Int>("simSlot")
                    val messageId = call.argument<String>("messageId")
                    if (phone.isNullOrBlank() || message == null) {
                        result.error("BAD_ARGS", "phone and message are required", null)
                        return@setMethodCallHandler
                    }
                    try {
                        sendSms(phone, message, simSlot, messageId, recipientOf(call))
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("SEND_FAILED", e.message, null)
                    }
                }
                "sendDataSms" -> {
                    val phone = call.argument<String>("phone")
                    val payload = call.argument<String>("payload")
                    val port = call.argument<Int>("port") ?: 0
                    val simSlot = call.argument<Int>("simSlot")
                    val messageId = call.argument<String>("messageId")
                    if (phone.isNullOrBlank() || payload == null) {
                        result.error("BAD_ARGS", "phone and payload are required", null)
                        return@setMethodCallHandler
                    }
                    try {
                        sendDataSms(phone, payload, port, simSlot, messageId, recipientOf(call))
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("SEND_FAILED", e.message, null)
                    }
                }
                "sendMms" -> {
                    val phone = call.argument<String>("phone")
                    val subject = call.argument<String>("subject") ?: ""
                    val text = call.argument<String>("text") ?: ""
                    val attachments = call.argument<List<Map<String, Any?>>>("attachments")
                        ?: emptyList()
                    val simSlot = call.argument<Int>("simSlot")
                    val messageId = call.argument<String>("messageId")
                    if (phone.isNullOrBlank()) {
                        result.error("BAD_ARGS", "phone is required", null)
                        return@setMethodCallHandler
                    }
                    try {
                        sendMms(phone, subject, text, attachments, simSlot, messageId)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("SEND_FAILED", e.message, null)
                    }
                }
                "getSims" -> {
                    try {
                        result.success(listSims())
                    } catch (e: Exception) {
                        result.error("SIM_LIST_FAILED", e.message, null)
                    }
                }
                "placeCall" -> {
                    val phone = call.argument<String>("phone")
                    val simSlot = call.argument<Int>("simSlot")
                    if (phone.isNullOrBlank()) {
                        result.error("BAD_ARGS", "phone is required", null)
                        return@setMethodCallHandler
                    }
                    try {
                        placeCall(phone, simSlot)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("CALL_FAILED", e.message, null)
                    }
                }
                "startService" -> {
                    GatewayForegroundService.start(ctx)
                    result.success(true)
                }
                "stopService" -> {
                    GatewayForegroundService.stop(ctx)
                    result.success(true)
                }
                "getDataDir" -> result.success(EventStore.root(ctx).path)
                "isServiceRunning" -> result.success(GatewayForegroundService.isRunning)
                else -> result.notImplemented()
            }
        }

        EventChannel(messenger, EVENT_CHANNEL).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(args: Any?, sink: EventChannel.EventSink?) {
                    eventSink = sink
                }
                override fun onCancel(args: Any?) {
                    eventSink = null
                }
            })
    }

    /// Which of a message's recipients a send is for, echoed in its status events
    /// so Dart can tell when all of them have been reached.
    private class Recipient(val index: Int, val count: Int)

    private fun recipientOf(call: MethodCall) =
        Recipient(call.argument<Int>("recipient") ?: 0, call.argument<Int>("recipients") ?: 1)

    private fun hasPhoneStatePermission(): Boolean =
        ContextCompat.checkSelfPermission(
            ctx, Manifest.permission.READ_PHONE_STATE
        ) == PackageManager.PERMISSION_GRANTED

    private fun defaultSmsManager(): SmsManager =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S)
            ctx.getSystemService(SmsManager::class.java)
        else
            @Suppress("DEPRECATION") SmsManager.getDefault()

    /// Resolves the SmsManager for a send. A null slot means "use the default
    /// SIM". A non-null slot is honoured strictly: if the slot can't be targeted
    /// (permission missing, or no active subscription in that slot) we throw
    /// rather than silently falling back to the default SIM, so the caller learns
    /// the message did NOT go out on the SIM it asked for.
    private fun smsManagerFor(simSlot: Int?): SmsManager {
        if (simSlot == null) return defaultSmsManager()
        if (!hasPhoneStatePermission()) {
            throw IllegalStateException(
                "cannot target SIM slot $simSlot: READ_PHONE_STATE permission not granted")
        }
        val sm = ctx.getSystemService(SubscriptionManager::class.java)
            ?: throw IllegalStateException("SubscriptionManager unavailable on this device")
        val info = sm.getActiveSubscriptionInfoForSimSlotIndex(simSlot)
            ?: throw IllegalArgumentException("SIM slot $simSlot has no active subscription")
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S)
            ctx.getSystemService(SmsManager::class.java)
                .createForSubscriptionId(info.subscriptionId)
        else
            @Suppress("DEPRECATION")
            SmsManager.getSmsManagerForSubscriptionId(info.subscriptionId)
    }

    /// Enumerates the active SIMs so the server/UI can present real slot choices
    /// (carrier, number) instead of guessing at slot indices. Requires
    /// READ_PHONE_STATE; returns an empty list when the permission isn't granted
    /// yet or the device has no telephony.
    private fun listSims(): List<Map<String, Any?>> {
        if (!hasPhoneStatePermission()) return emptyList()
        val sm = ctx.getSystemService(SubscriptionManager::class.java) ?: return emptyList()
        val infos = try {
            sm.activeSubscriptionInfoList
        } catch (e: SecurityException) {
            null
        } ?: return emptyList()
        return infos
            .sortedBy { it.simSlotIndex }
            .map { info ->
                mapOf(
                    "slot" to info.simSlotIndex,
                    "subscription_id" to info.subscriptionId,
                    "carrier" to (info.carrierName?.toString() ?: ""),
                    "number" to (info.number ?: ""),
                    "display_name" to (info.displayName?.toString() ?: ""),
                )
            }
    }

    /// Builds a PendingIntent that, when fired by the radio, broadcasts the
    /// send/delivery outcome to SmsStatusReceiver (tagged with the message id,
    /// and with which recipient and SMS part of it this is).
    private fun statusPendingIntent(
        messageId: String?,
        phone: String,
        kind: String,
        to: Recipient = Recipient(0, 1),
        part: Int = 0,
        parts: Int = 1,
        pduFile: String? = null,
    ): PendingIntent {
        val intent = Intent(ctx, SmsStatusReceiver::class.java).apply {
            action = STATUS_ACTION
            putExtra("messageId", messageId)
            putExtra("phone", phone)
            putExtra("kind", kind)
            putExtra("recipient", to.index)
            putExtra("recipients", to.count)
            putExtra("part", part)
            putExtra("parts", parts)
            putExtra("pduFile", pduFile)
        }
        val requestCode = "${messageId.orEmpty()}|$phone|$kind|${to.index}|$part".hashCode()
        // The platform adds the delivery report to the intent it sends, which it
        // can only do to a mutable one. Safe here, as the intent is explicit and
        // its receiver not exported.
        val mutability = when {
            kind != "delivered" -> PendingIntent.FLAG_IMMUTABLE
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.S -> PendingIntent.FLAG_MUTABLE
            else -> 0
        }
        return PendingIntent.getBroadcast(
            ctx, requestCode, intent, PendingIntent.FLAG_UPDATE_CURRENT or mutability
        )
    }

    /// Places a phone call. Requires the CALL_PHONE permission (requested in Dart
    /// via the phone permission group).
    ///
    /// Uses TelecomManager.placeCall, which routes through the system telecom
    /// service rather than starting the dialer activity ourselves. This is what
    /// lets the call go through when the screen is locked / the app is in the
    /// background — a plain startActivity(ACTION_CALL) is blocked by Android's
    /// background-activity-start restrictions in that state. Falls back to
    /// ACTION_CALL only on very old devices without TelecomManager.placeCall.
    ///
    /// A non-null simSlot dials through that SIM's calling account. Unlike a
    /// send, a slot that cannot be resolved is *not* fatal: the call still goes
    /// out on the phone's default account. A call the user placed to reach
    /// somebody is worth more than the SIM it left on, and unlike an SMS there
    /// is no per-message cost surprise in getting it wrong.
    private fun placeCall(phone: String, simSlot: Int?) {
        val uri = Uri.fromParts("tel", phone, null)
        val hasPerm = ContextCompat.checkSelfPermission(
            ctx, Manifest.permission.CALL_PHONE
        ) == PackageManager.PERMISSION_GRANTED
        if (!hasPerm) {
            throw SecurityException("CALL_PHONE permission not granted")
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val telecom = ctx.getSystemService(TelecomManager::class.java)
            if (telecom != null) {
                val extras = Bundle()
                phoneAccountFor(telecom, simSlot)?.let {
                    extras.putParcelable(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, it)
                }
                telecom.placeCall(uri, extras)
                return
            }
        }
        val intent = Intent(Intent.ACTION_CALL, uri)
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        ctx.startActivity(intent)
    }

    /// The calling account belonging to a SIM slot, or null to leave the choice
    /// to the system.
    ///
    /// Telephony accounts are keyed by subscription id — the handle's id is the
    /// subscription id as a string — so the slot is resolved to a subscription
    /// first, exactly as a send does. Reading the account list needs
    /// READ_PHONE_STATE; without it the system asks the user or uses the
    /// default, which is the same outcome as passing nothing.
    private fun phoneAccountFor(telecom: TelecomManager, simSlot: Int?): PhoneAccountHandle? {
        if (simSlot == null || !hasPhoneStatePermission()) return null
        val sm = ctx.getSystemService(SubscriptionManager::class.java) ?: return null
        val info = sm.getActiveSubscriptionInfoForSimSlotIndex(simSlot) ?: return null
        val subId = info.subscriptionId.toString()
        return try {
            telecom.callCapablePhoneAccounts.firstOrNull { it.id == subId }
        } catch (e: SecurityException) {
            null
        }
    }

    private fun sendSms(
        phone: String, message: String, simSlot: Int?, messageId: String?, to: Recipient
    ) {
        val sms = smsManagerFor(simSlot)
        val parts = sms.divideMessage(message)
        if (parts.size > 1) {
            fun intents(kind: String) = parts.indices.mapTo(ArrayList<PendingIntent>()) {
                statusPendingIntent(messageId, phone, kind, to, it, parts.size)
            }
            sms.sendMultipartTextMessage(
                phone, null, parts, intents("sent"), intents("delivered")
            )
        } else {
            sms.sendTextMessage(
                phone, null, message,
                statusPendingIntent(messageId, phone, "sent", to),
                statusPendingIntent(messageId, phone, "delivered", to),
            )
        }
    }

    /// Sends a binary data SMS: base64 [payload] to [port] on the chosen SIM.
    private fun sendDataSms(
        phone: String, payload: String, port: Int, simSlot: Int?, messageId: String?,
        to: Recipient
    ) {
        val bytes = android.util.Base64.decode(payload, android.util.Base64.DEFAULT)
        val sms = smsManagerFor(simSlot)
        val sentPI = statusPendingIntent(messageId, phone, "sent", to)
        val deliveredPI = statusPendingIntent(messageId, phone, "delivered", to)
        sms.sendDataMessage(phone, null, port.toShort(), bytes, sentPI, deliveredPI)
    }

    /// Deletes composed MMS PDUs whose send never reported back. They hold the
    /// message in the clear, and normally go as soon as it has been sent.
    private fun deleteOldPdus() {
        val cutoff = System.currentTimeMillis() - 24 * 60 * 60 * 1000L
        ctx.cacheDir.listFiles { f ->
            f.name.startsWith("mms_") && f.name.endsWith(".pdu") && f.lastModified() < cutoff
        }?.forEach { it.delete() }
    }

    /// Sends an MMS with an optional subject/text and attachments
    /// ([{filename, content_type, data(base64)}]) via SmsManager. Best-effort:
    /// actual delivery depends on the carrier's MMSC and APN configuration. The
    /// M-Send.req PDU is composed by MmsPduBuilder and handed to the platform,
    /// which routes it through the carrier's MMS stack.
    private fun sendMms(
        phone: String,
        subject: String,
        text: String,
        attachments: List<Map<String, Any?>>,
        simSlot: Int?,
        messageId: String?
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.LOLLIPOP) {
            throw IllegalStateException("MMS send requires Android 5.0+")
        }
        val parts = ArrayList<MmsPduBuilder.Part>()
        if (text.isNotEmpty()) {
            parts.add(MmsPduBuilder.Part("text.txt", "text/plain", text.toByteArray()))
        }
        for (a in attachments) {
            val name = a["filename"] as? String ?: "attachment"
            val ct = a["content_type"] as? String ?: "application/octet-stream"
            val dataB64 = a["data"] as? String ?: continue
            val bytes = android.util.Base64.decode(dataB64, android.util.Base64.DEFAULT)
            parts.add(MmsPduBuilder.Part(name, ct, bytes))
        }
        if (parts.isEmpty()) throw IllegalArgumentException("MMS has no content")

        val sms = smsManagerFor(simSlot)
        val pdu = MmsPduBuilder.buildSendReq(phone, subject, parts)
        val cacheFile = File.createTempFile("mms_", ".pdu", ctx.cacheDir)
        cacheFile.writeBytes(pdu)
        val contentUri = androidx.core.content.FileProvider.getUriForFile(
            ctx, "${ctx.packageName}.fileprovider", cacheFile
        )
        val sentPI = statusPendingIntent(messageId, phone, "sent", pduFile = cacheFile.name)
        sms.sendMultimediaMessage(ctx, contentUri, null, null, sentPI)
    }
}
