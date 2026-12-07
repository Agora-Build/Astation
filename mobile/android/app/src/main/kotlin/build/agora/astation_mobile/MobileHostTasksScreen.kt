package build.agora.astation_mobile

import android.app.Activity
import android.app.AlertDialog
import android.text.InputType
import android.view.WindowManager
import android.widget.EditText
import android.widget.LinearLayout
import java.util.UUID
import kotlin.coroutines.resume
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine

internal class MobileHostTasksScreen(private val activity: Activity) {
    private suspend fun <T> dialog(title: String, setup: AlertDialog.Builder.((T?) -> Unit) -> Unit): T? =
        suspendCancellableCoroutine { waiter ->
            val finish: (T?) -> Unit = { if (waiter.isActive) waiter.resume(it) }
            val builder = AlertDialog.Builder(activity).setTitle(title)
                .setNegativeButton("Cancel") { _, _ -> finish(null) }.setOnCancelListener { finish(null) }
            builder.setup(finish)
            val shown = builder.create()
            shown.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
            shown.show()
            waiter.invokeOnCancellation { activity.runOnUiThread { shown.dismiss() } }
        }

    suspend fun choose(title: String, rows: List<String>): Int? = dialog(title) { done ->
        setItems(rows.toTypedArray()) { _, index -> done(index) }
    }

    suspend fun message(title: String, text: String, button: String = "Done"): Boolean =
        dialog<Boolean>(title) { done -> setMessage(text).setPositiveButton(button) { _, _ -> done(true) } } == true

    private suspend fun <T> waiting(label: String, operation: suspend () -> T): T = coroutineScope {
        val scope = this
        var shown: AlertDialog? = null
        val indicator = launch {
            delay(300)
            shown = AlertDialog.Builder(activity).setMessage(label)
                .setNegativeButton("Close") { _, _ -> scope.cancel() }
                .setOnCancelListener { scope.cancel() }.show()
        }
        try { operation() } finally { indicator.cancel(); shown?.dismiss() }
    }

    private suspend fun fields(title: String, subtitle: String, hints: List<String>, button: String): List<String>? =
        dialog(title) { done ->
            val form = LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                val inset = (24 * resources.displayMetrics.density).toInt()
                setPadding(inset, 0, inset, 0)
            }
            val inputs = hints.map { label ->
                EditText(activity).apply {
                    hint = label
                    if (label == "Message") { minLines = 2; maxLines = 5 }
                    else {
                        setSingleLine()
                        inputType = if (label == "Route revision") InputType.TYPE_CLASS_NUMBER
                            else InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
                    }
                    form.addView(this)
                }
            }
            setMessage(subtitle).setView(form).setPositiveButton(button) { _, _ -> done(inputs.map { it.text.toString() }) }
        }

    suspend fun run(tasks: MobileHostTasks, host: String) {
        if (!(tasks.canReadReply || tasks.canReadStatus || tasks.canSend)) {
            message("Tasks", "This host and phone need a task-capable connection with control access.")
            return
        }
        while (true) {
            val recent = tasks.recent
            val actions = buildList {
                if (tasks.canSend) add("Send a task")
                if (recent.isNotEmpty()) add("Recent tasks")
                add("Look up a task ID")
            }
            val chosen = choose("Tasks on $host", actions) ?: return
            val id = when (actions[chosen]) {
                "Recent tasks" -> {
                    val index = choose("Recent tasks", recent.map { (id, session) -> "$id\n$session" }) ?: continue
                    recent[index].first
                }
                "Send a task" -> {
                    val sent = compose(tasks) ?: continue
                    if (!message("Task status", sent.description + "\n\n" + sent.id, "Check task")) continue
                    sent.id
                }
                else -> fields("Look up a task", host, listOf("Original task ID"), "Read")
                    ?.single()?.trim()?.lowercase() ?: continue
            }
            val parsed = runCatching { UUID.fromString(id) }.getOrNull()
            if (parsed == null || parsed.toString() != id || parsed.version() !in 4..5 || parsed.variant() != 2) {
                message("Look up a task", "Enter the original task ID from Atem.")
                continue
            }
            do {
                val parts = waiting("Checking the original task...") {
                    buildList {
                        if (tasks.canReadStatus) add(answer { tasks.status(id) })
                        if (tasks.canReadReply) add(answer { tasks.reply(id) })
                    }
                }
                if (parts.isEmpty()) return
                val refresh = dialog<Boolean>("Task on $host") { done ->
                    setMessage(parts.joinToString("\n\n") + "\n\n" + id)
                    setPositiveButton("Refresh") { _, _ -> done(true) }
                    setNegativeButton("Back") { _, _ -> done(false) }
                }
            } while (refresh == true)
        }
    }

    private suspend fun compose(tasks: MobileHostTasks): MobileHostTasks.Submission? {
        val sessions = tasks.running
        if (sessions.isEmpty()) { message("Send a task", "This host has no running agents."); return null }
        val index = choose("Choose an agent", sessions.map { "${it.provider} - ${it.cwdLabel}\n${it.sessionId}" }) ?: return null
        val session = sessions[index]
        val route = if (tasks.discoversRoutes) {
            val routes = waiting("Checking approved routes...") { tasks.routes(session) }
            if (routes.isEmpty()) { message("Send a task", "No route is approved for this agent."); return null }
            routes.singleOrNull() ?: routes[choose("Choose a route", routes.map { "${it.label} (${it.id})" }) ?: return null]
        } else null
        val labels = if (route == null) listOf("Approved route", "Route revision", "Message") else listOf("Message")
        val draft = fields("Send a task", listOfNotNull(session.provider, session.cwdLabel, route?.label).joinToString("\n"),
            labels, "Send") ?: return null
        val selected = route ?: MobileHostTasks.Route(draft[0].trim(), draft[1].trim().toLongOrNull() ?: 0, draft[0])
        val prompt = draft.last()
        if (selected.id.isBlank() || selected.revision <= 0 || prompt.isBlank()) {
            message("Send a task", "Enter a message and choose a valid route.")
            return null
        }
        return waiting("Sending the task...") { tasks.send(session, selected, prompt) }
    }

    private suspend fun answer(read: suspend () -> String): String = try {
        read()
    } catch (_: TimeoutCancellationException) {
        "Atem did not answer in time. Refresh to check the original task."
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: HostWorkRefused) {
        if (error.reason == "forbidden") "Atem could not return this task for this phone."
        else "Atem could not return this part of the task (${error.reason})."
    } catch (_: Exception) {
        "Check the original task ID and reconnect to try again."
    }
}
