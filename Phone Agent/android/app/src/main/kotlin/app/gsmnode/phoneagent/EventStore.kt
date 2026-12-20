package app.gsmnode.phoneagent

import android.content.Context
import android.util.Log
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.Locale

/// Records what the broadcast receivers see as one JSON file per event, for Dart
/// to pick up and delete (see GatewayStore in lib/services/gateway_store.dart).
///
/// The disk is the only hand-over, with SmsBridge.signal() as a mere nudge. An
/// SMS can be what starts the process, in which case it arrives well before Dart
/// is listening, and handing it straight over would lose it.
object EventStore {

    private const val TAG = "EventStore"

    // A backstop for a gateway that records but never gets to run.
    private const val MAX_EVENTS = 1000

    private var counter = 0

    /// Not in filesDir: messages have no place in a backup.
    fun root(context: Context): File =
        File(context.noBackupFilesDir, "gateway").apply { mkdirs() }

    /// Whether the user has the gateway switched on. Reads the preference Dart
    /// keeps (Storage.gatewayEnabled), since this has to be known without Dart.
    fun gatewayEnabled(context: Context): Boolean =
        context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            .getBoolean("flutter.gateway_enabled", false)

    /// Stores an event of the given kind, unless the gateway is switched off.
    @Synchronized
    fun append(context: Context, kind: String, payload: Map<String, Any?>) {
        if (!gatewayEnabled(context) && !GatewayForegroundService.isRunning) return
        try {
            val dir = File(root(context), "events").apply { mkdirs() }
            val names = dir.list { _, name -> name.endsWith(".json") }.orEmpty()
            if (names.size >= MAX_EVENTS) {
                names.sorted().take(names.size - MAX_EVENTS + 1).forEach {
                    Log.w(TAG, "too many unread events, dropping $it")
                    File(dir, it).delete()
                }
            }
            // Sorts by arrival; the counter separates events of one millisecond.
            val id = String.format(
                Locale.ROOT, "%013d-%06d", System.currentTimeMillis(), counter++ % 1_000_000
            )
            // Renamed into place, so Dart never reads a file still being written.
            val tmp = File(dir, "$id.tmp")
            FileOutputStream(tmp).use {
                it.write(JSONObject(payload + ("kind" to kind)).toString().toByteArray())
                it.fd.sync()
            }
            if (!tmp.renameTo(File(dir, "$id.json"))) throw IOException("rename failed")
        } catch (e: IOException) {
            Log.e(TAG, "could not record a $kind event", e)
        }
        SmsBridge.signal()
    }
}
