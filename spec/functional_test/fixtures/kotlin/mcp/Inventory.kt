import io.modelcontextprotocol.kotlin.sdk.server.Server
import io.modelcontextprotocol.kotlin.sdk.types.Implementation
import io.modelcontextprotocol.kotlin.sdk.types.PromptArgument
import io.modelcontextprotocol.kotlin.sdk.types.ToolSchema
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject

fun Server.register() {
    addTool(name = "lookup", description = "Search", inputSchema = ToolSchema(properties = buildJsonObject {
        put("query", buildJsonObject { put("type", JsonPrimitive("string")) })
        put("limit", buildJsonObject { put("type", JsonPrimitive("integer")) })
    })) { _ -> TODO() }
    addPrompt("summarize", "Summarize", listOf(PromptArgument(name = "style"))) { _ -> TODO() }
    addResource(uri = "data://catalog", name = "catalog") { _ -> TODO() }
    addResourceTemplate(uriTemplate = "data://items/{id}{?locale}", name = "item") { _, _ -> TODO() }
}

val identity = Implementation(name = "inventory", version = "1.0")

private val privateServer: Server = TODO()
internal lateinit var delayedServer: Server

fun registerModifiedServers() {
    privateServer.addTool(name = "private_lookup") { _ -> TODO() }
    delayedServer.addTool(name = "delayed_lookup") { _ -> TODO() }
}

fun fake() {
    val unrelated = LocalRouter()
    unrelated.addTool(name = "unrelated") { _ -> TODO() }
}
