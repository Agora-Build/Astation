package build.agora.astation_mobile

import uniffi.atem_client_ffi.ApprovalChoice
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.Outgoing

// STAND-IN for the client's answers to questions, with the client's own names. The pinned client doesn't have them yet, so
// no answer reaches a host, and a denial of more than 512 bytes neither. With the first client that has them this file goes,
// and nothing else changes: `MobileAgentApprovals.kt` imports all the client's names.

/** The numbers of the chosen options from 0, rising, and the person's own words. */
internal data class QuestionAnswer(val options: List<UInt>, val text: String?)

/** Only ever sent with answers, which [submitApproval] refuses. */
internal val ApprovalChoice.Companion.ANSWER get() = ApprovalChoice.DENY

internal fun ClientConnection.submitApproval(sessionId: String, requestId: String, approvalId: String, decision: ApprovalChoice,
    ruleId: String?, message: String?, answers: List<QuestionAnswer>?, nowMs: ULong): Outgoing =
    if (answers == null) submitApproval(sessionId, requestId, approvalId, decision, ruleId, message, nowMs)
    else throw AtemException.Request("host feature not available")
