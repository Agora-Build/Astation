package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject

/** The text of [key], [min] to [max] bytes, with no control character but [also]. */
internal fun boundedText(json: JSONObject, key: String, min: Int, max: Int, also: String = ""): String =
    (json.get(key) as String).also { require(isBoundedText(it, min, max, also)) }

internal fun isBoundedText(text: String, min: Int, max: Int, also: String = "") =
    text.toByteArray().size in min..max && text.none { it.isISOControl() && it !in also }

/** What Claude asks before it goes on: one to four questions, or whether its plan is right. */
internal data class MobileAsk(val questions: List<Question>, val plan: String?) {
    data class Option(val label: String, val description: String)
    data class Question(val header: String, val text: String, val several: Boolean, val options: List<Option>)

    /** The numbers of the chosen options, rising from 0, and the person's own words. */
    data class Answer(val options: List<Int>, val text: String?) {
        fun fits(question: Question): Boolean {
            val given = options.size + (if (text == null) 0 else 1)
            return (if (question.several) given > 0 else given == 1) && isAbout(question)
        }
        /** Whether it can stand in the chat as given. The terminal also takes words beside one choice, and no answer. */
        fun isAbout(question: Question) = options.zipWithNext().all { (one, next) -> one < next } &&
            options.all { it in question.options.indices } && (text == null || isBoundedText(text, 1, MOST_WORDS, "\n\t"))
        fun json(): JSONObject = JSONObject().put("options", JSONArray(options)).put("text", text)
        fun presentation() = mapOf("options" to options, "text" to text)
    }

    /** Whether [answers] has one for each question, in order. */
    fun takes(answers: List<Answer>) = questions.isNotEmpty() && answers.size == questions.size &&
        answers.zip(questions).all { (answer, question) -> answer.fits(question) }

    fun presentation(): Map<String, Any> = if (plan != null) mapOf("plan" to plan) else mapOf("questions" to questions.map { question ->
        mapOf("header" to question.header, "text" to question.text, "several" to question.several,
            "options" to question.options.map { mapOf("label" to it.label, "description" to it.description) })
    })

    companion object {
        /** Of the person's words, here and with a denial. */
        const val MOST_WORDS = 2048

        /** The question or plan of an approval, null for an ordinary one. */
        fun read(approval: JSONObject): MobileAsk? {
            val asked = !approval.isNull("questions")
            if (!asked && approval.isNull("plan")) return null
            // Never both, and no rule to save with either.
            require(asked == approval.isNull("plan") && approval.getJSONArray("always_rules").length() == 0)
            if (!asked) return MobileAsk(emptyList(), boundedText(approval, "plan", 1, 32_768, "\n\t"))
            val questions = approval.getJSONArray("questions")
            require(questions.length() in 1..4)
            return MobileAsk((0 until questions.length()).map { question(questions.getJSONObject(it)) }, null)
        }

        private fun question(json: JSONObject): Question {
            val options = json.getJSONArray("options")
            require(options.length() in 1..8)
            return Question(boundedText(json, "header", 0, 64), boundedText(json, "question", 1, 2048, "\n"),
                json.get("multi_select") as Boolean, (0 until options.length()).map(options::getJSONObject).map {
                    Option(boundedText(it, "label", 1, 256), boundedText(it, "description", 0, 1024, "\n"))
                })
        }

        /** An answered card's answers. */
        fun answers(json: JSONArray): List<Answer> = (0 until json.length()).map(json::getJSONObject).map { row ->
            val options = row.getJSONArray("options")
            Answer((0 until options.length()).map { options.get(it) as Int }, if (row.isNull("text")) null else row.get("text") as String)
        }

        /** What was chosen on this phone. */
        fun chosen(given: Any?): List<Answer> = (given as List<*>).map { row ->
            row as Map<*, *>
            Answer((row["options"] as List<*>).map { it as Int }, row["text"] as String?)
        }

        /** What became of a question or plan, as the chat tells it on every device. Null for an ordinary approval. */
        fun record(part: JSONObject): Map<String, Any?>? {
            val ask = read(part)
            val state = part.opt("state")
            val answers = if (part.isNull("answers")) null else answers(part.getJSONArray("answers"))
            require(if (answers == null) state != "answered" else state in GIVEN && ask != null && ask.plan == null &&
                answers.size == ask.questions.size && answers.zip(ask.questions).all { (answer, question) -> answer.isAbout(question) })
            if (ask == null) return null
            val id = part.getString("approval_id")
            require(MobileHostPairing.uuid(id) && state in STATES)
            val note = if (part.isNull("note")) null else boundedText(part, "note", 0, MOST_WORDS, "\n\t")
            return ask.presentation() + mapOf("id" to id, "state" to state, "answers" to answers?.map { it.presentation() }, "note" to note)
        }

        /** The bytes of a chat part's texts, which count toward its message's. */
        fun textBytes(part: JSONObject): Int {
            fun bytes(json: JSONObject, vararg keys: String) = keys.sumOf { (json.opt(it) as? String)?.toByteArray()?.size ?: 0 }
            if (part.opt("id") == "atem:truncated" && part.opt("markdown") == "\u2026 (truncated)") return 0
            fun rows(json: JSONObject, key: String) = json.optJSONArray(key)?.let { rows -> (0 until rows.length()).map(rows::getJSONObject) }.orEmpty()
            return bytes(part, "markdown", "name", "summary", "tool", "note", "plan", "text") +
                rows(part, "always_rules").sumOf { bytes(it, "rule_id", "label", "scope") } +
                rows(part, "questions").sumOf { question ->
                    bytes(question, "header", "question") + rows(question, "options").sumOf { bytes(it, "label", "description") }
                } + rows(part, "answers").sumOf { bytes(it, "text") }
        }

        private val GIVEN = setOf("answered", "answered_terminal")
        private val STATES = setOf("pending", "allowed", "always_allowed", "denied", "answered_terminal", "expired", "closed",
            "auto_allowed", "answered")
    }
}
