package build.agora.astation_mobile

import uniffi.atem_client_ffi.ItemStatus
import uniffi.atem_client_ffi.ScheduleAct
import uniffi.atem_client_ffi.ScheduleDetail
import uniffi.atem_client_ffi.ScheduleDueRun
import uniffi.atem_client_ffi.ScheduleEndedBy
import uniffi.atem_client_ffi.ScheduleInfo
import uniffi.atem_client_ffi.SchedulePauseReason
import uniffi.atem_client_ffi.ScheduleRun
import uniffi.atem_client_ffi.ScheduleSession
import uniffi.atem_client_ffi.ScheduleState
import uniffi.atem_client_ffi.ScheduleTiming
import uniffi.atem_client_ffi.itemStatusInfo
import uniffi.atem_client_ffi.scheduleLimits

/**
 * One host's schedules (Atem's messages-and-tasks contract, section 16) as this phone last read them, in the order
 * they were made. Kept in this run of the app, across the host's channels.
 */
internal class MobileHostSchedules {
    /** What this phone asks of them. */
    sealed interface Change {
        /** A new one, for a running session. */
        data class Add(val session: ScheduleSession, val text: String, val run: Long, val timing: ScheduleTiming) : Change
        /** `rev` is the one last read. Without `timing` the times stay; with it the schedule starts anew. */
        data class Edit(val id: String, val rev: Long, val text: String, val run: Long, val timing: ScheduleTiming?) : Change
        data class Act(val id: String, val rev: Long, val act: ScheduleAct) : Change
    }

    /** The IDs a change goes under. */
    data class Names(val schedule: String, val request: String)

    var rows = emptyList<ScheduleInfo>()
        private set

    /** The changes the host didn't answer: one goes again under the same IDs, and counts once. */
    val unanswered = mutableMapOf<Change, Names>()

    /** The host listed them in this run. */
    var isRead = false
        private set

    /** The host's answer to `schedule_list`: one it no longer names is gone. */
    fun read(all: List<ScheduleInfo>) { rows = all; isRead = true }

    /** The state the host gives now, whatever its `rev`. */
    fun take(schedule: ScheduleInfo) {
        rows = if (rows.any { it.scheduleId == schedule.scheduleId }) rows.map { if (it.scheduleId == schedule.scheduleId) schedule else it }
        else rows + schedule
    }

    /** The host was asked for this one and doesn't know it. */
    fun drop(id: String) { rows = rows.filter { it.scheduleId != id } }

    fun names(change: Change, makeId: () -> String) = unanswered[change] ?: Names(when (change) {
        is Change.Add -> makeId()
        is Change.Edit -> change.id
        is Change.Act -> change.id
    }, makeId())

    /** As the gateway hands them over. */
    fun presentation() = rows.map { presentation(it) }

    companion object {
        /** An act by its name in the gateway. */
        fun act(name: String) = when (name) {
            "pause" -> ScheduleAct.PAUSE
            "resume" -> ScheduleAct.RESUME
            "renew" -> ScheduleAct.RENEW
            "let_end" -> ScheduleAct.LET_END
            "end" -> ScheduleAct.END
            else -> throw IllegalArgumentException(name)
        }

        /** Why a request didn't go through, as the gateway's code and text. */
        fun failure(error: Throwable, limit: () -> Int = { scheduleLimits().schedules.toInt() }): Pair<String, String> =
            when ((error as? HostWorkRefused)?.reason) {
                "stale_target" -> "stale_target" to "This schedule has changed. Look at it again."
                "invalid_request" -> "invalid_request" to "The host can’t do that now. Look at the schedule again."
                "forbidden" -> "forbidden" to "This schedule is gone."
                "busy" -> "busy" to "This host has ${limit()} schedules. End one first."
                else -> MobileHostItems.failure(error)
            }

        private val coreName: (ItemStatus) -> String = { itemStatusInfo(it).name }

        /** As the gateway hands it over. Times are in milliseconds. */
        fun presentation(schedule: ScheduleInfo, statusName: (ItemStatus) -> String = coreName): Map<String, Any> {
            val state = schedule.state
            val row = mutableMapOf<String, Any>("id" to schedule.scheduleId, "rev" to schedule.rev.toLong(), "sender" to schedule.sender,
                "provider" to schedule.agent.provider, "cwd" to schedule.agent.cwdLabel, "text" to schedule.text,
                "every" to schedule.everyMs.toLong(), "length" to schedule.lengthMs.toLong(), "run" to schedule.runMs.toLong(),
                "startsAt" to schedule.startsAt.toLong(), "endsAt" to schedule.endsAt.toLong(),
                "asksRenewal" to schedule.asksRenewal, "mayRenew" to schedule.mayRenew, "done" to schedule.done.toLong(),
                "failed" to schedule.failed.toLong(), "missed" to schedule.missed.toLong(), "failures" to schedule.failures.toLong(),
                "state" to when (state) {
                    is ScheduleState.Active -> "active"
                    is ScheduleState.Paused -> "paused"
                    is ScheduleState.Ended -> "ended"
                })
            if (state is ScheduleState.Paused && state.reason == SchedulePauseReason.SENDER_REMOVED) row["reason"] = "sender_removed"
            if (state is ScheduleState.Ended) {
                row["endedAt"] = state.at.toLong()
                (state.`by` as? ScheduleEndedBy.Member)?.let { row["endedBy"] = it.deviceId }
            }
            schedule.agent.session?.let { row["session"] = it.sessionId }
            schedule.nextAt?.let { row["nextAt"] = it.toLong() }
            schedule.last?.let { row["last"] = presentation(it, statusName) }
            schedule.waits?.let { row["waits"] = presentation(it) }
            schedule.lastMissed?.let { row["lastMissed"] = presentation(it) }
            return row
        }

        fun presentation(detail: ScheduleDetail, statusName: (ItemStatus) -> String = coreName): Map<String, Any> =
            mapOf("text" to detail.text, "runs" to detail.runs.map { presentation(it, statusName) })

        // The reasons' names are those on the wire.
        private fun presentation(run: ScheduleDueRun): Map<String, Any> =
            mapOf("dueAt" to run.dueAt.toLong(), "reason" to run.reason.name.lowercase())

        private fun presentation(run: ScheduleRun, statusName: (ItemStatus) -> String): Map<String, Any> {
            val row = mutableMapOf<String, Any>("id" to run.taskId, "dueAt" to run.dueAt.toLong(), "status" to statusName(run.status),
                "at" to run.at.toLong())
            run.reason?.let { row["reason"] = it.text }
            run.answer?.let { row["answer"] = it }
            return row
        }
    }
}
