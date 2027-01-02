package build.agora.astation_mobile

import android.content.Context
import org.json.JSONObject
import uniffi.atem_client_ffi.ActivityEntry
import uniffi.atem_client_ffi.ActivityFrom
import uniffi.atem_client_ffi.ActivityTo
import uniffi.atem_client_ffi.ItemInfo
import uniffi.atem_client_ffi.ItemKind
import uniffi.atem_client_ffi.ItemStatus

/**
 * One host's tasks in this run of the app, kept across its channels: those of the host's activity list for a device
 * that manages, else only the ones sent from here. No task text is saved, and of a deleted task only its ID.
 */
internal class MobileHostTasks(private val host: String, private val loadHidden: () -> Set<String>,
    private val storeHidden: (Set<String>) -> Unit) {
    constructor(context: Context, owner: String, host: String) : this(host,
        { context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).getStringSet("$owner $host", null).orEmpty() },
        { ids ->
            context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).edit()
                .apply { if (ids.isEmpty()) remove("$owner $host") else putStringSet("$owner $host", ids) }.apply()
        },
    )

    private class Sent(val session: String, val words: String)

    private var device = ""
    private val entries = mutableMapOf<String, ActivityEntry>()
    private val sent = mutableMapOf<String, Sent>()

    /** The tasks the host hasn't answered, by session and words. It runs a task it already has only once, so the same
     * words go again as the very same request. */
    val unanswered = mutableMapOf<Pair<String, String>, JSONObject>()

    /** The tasks sent from here that aren't finished. */
    val unfinished get() = sent.keys.filter { entries[it]?.finished == false }

    /** A channel opened for [device], which reads the list from its start again if it may. */
    fun opened(device: String) {
        this.device = device
        entries.keys.retainAll(sent.keys)
    }

    /** Of two states of one task the newer stays, as `ActivityEntry.replaces` in Dart. */
    fun take(entry: ActivityEntry) {
        // A schedule's runs are inside it.
        if (entry.kind != ItemKind.TASK || entry.scheduleId != null || (entry.to as? ActivityTo.Host)?.hostId != host) return
        val listed = entries[entry.id]
        if (listed == null || entry.n > listed.n || entry.n == listed.n && entry.status > listed.status) entries[entry.id] = entry
    }

    /** The host's answer about one item. */
    fun take(item: ItemInfo) {
        entries[item.id]?.let { take(it.copy(status = item.status, reason = item.reason, n = item.n, changedAt = item.at)) }
    }

    /** The host took this device's task: Sent, until the host's own entry comes. */
    fun sent(id: String, session: String, words: String, at: Long) {
        sent[id] = Sent(session, words)
        take(ActivityEntry(0uL, id, ItemKind.TASK, null, null, ActivityFrom("member:$device", null),
            ActivityTo.Host(host, listOf(session)), ItemStatus.SENT, null, 0uL, at.toULong(), at.toULong()))
    }

    fun isSent(id: String) = id in sent

    /** The whole list was read: a deleted task it no longer holds needs no hiding. */
    fun listed() {
        val hidden = loadHidden()
        val kept = hidden.intersect(entries.keys)
        if (kept != hidden) storeHidden(kept)
    }

    /** This phone stops showing a finished task. */
    fun remove(id: String) {
        require(entries[id]?.finished == true)
        storeHidden(loadHidden() + id)
    }

    /** The agent's tasks as the gateway hands them over, newest first. */
    fun rows(session: String, entry: (ActivityEntry) -> Map<String, Any>): List<Map<String, Any>> {
        val hidden = loadHidden()
        // The host names no agent before the task reached one.
        return entries.values.filter { it.id !in hidden &&
            (session in (it.to as ActivityTo.Host).sessions || sent[it.id]?.session == session) }
            .sortedByDescending { it.createdAt }.take(MAXIMUM_ROWS).map { task ->
                val row = entry(task).toMutableMap()
                sent[task.id]?.let { row["prompt"] = it.words }
                if (task.from.sender == "member:$device") row["mine"] = true
                row
            }
    }

    private val ActivityEntry.finished get() = status == ItemStatus.COMPLETED || status == ItemStatus.CANCELLED

    companion object {
        const val PREFERENCES = "mobile.hidden-tasks.v1"
        const val MAXIMUM_ROWS = 32
    }
}
