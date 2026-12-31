package org.gargantua.browser

import org.json.JSONObject

internal data class AgentLlmProvider(val id: String, val name: String)

/** One menu for the whole harness. Only id is sent back when selecting a model. */
internal data class AgentModel(
    val id: String,
    val name: String,
    val llmProvider: AgentLlmProvider? = null,
    val namespace: String? = null
) {
    fun matches(query: String) = query.trim().split(' ', '　', '\t').all { token ->
        fun has(text: String): Boolean {
            if (token.firstOrNull()?.isDigit() != true || !token.endsWith("b", ignoreCase = true))
                return text.contains(token, ignoreCase = true)
            var start = text.indexOf(token, ignoreCase = true)
            while (start > 0 && text[start - 1].isDigit()) start = text.indexOf(token, start + 1, true)
            return start >= 0
        }
        has(id) || has(name) || has(llmProvider?.name.orEmpty())
    }

    companion object {
        fun decode(item: JSONObject) = AgentModel(
            item.getString("id"), item.getString("name"),
            item.optJSONObject("llmProvider")?.let { AgentLlmProvider(it.getString("id"), it.getString("name")) },
            item.text("namespace")
        )

        // Already-running sessions may be using a model hidden by the PC.
        fun hiddenRoute(id: String): AgentModel {
            if ('/' !in id) return AgentModel(id, id)
            val service = id.substringBefore('/')
            val path = id.substringAfter('/')
            val source = when (service) {
                "groq" -> "Groq"
                "openrouter" -> "OpenRouter"
                "google" -> "Google"
                "opencode" -> "OpenCode"
                else -> service
            }
            return AgentModel(id, path.substringAfterLast('/'), AgentLlmProvider(service, source),
                path.substringBeforeLast('/', "").ifEmpty { null })
        }
    }
}

internal sealed interface AgentModelRow {
    data class Heading(val source: AgentLlmProvider, val count: Int) : AgentModelRow
    data class Choice(val model: AgentModel) : AgentModelRow
}

internal fun modelRows(models: List<AgentModel>, query: String): List<AgentModelRow> = buildList {
    for ((source, matches) in models.filter { it.matches(query) }.groupBy { it.llmProvider }) {
        if (source != null) add(AgentModelRow.Heading(source, matches.size))
        for (model in matches) add(AgentModelRow.Choice(model))
    }
}
