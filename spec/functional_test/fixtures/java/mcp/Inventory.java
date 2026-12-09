import io.modelcontextprotocol.server.McpServer;
import io.modelcontextprotocol.server.McpServerFeatures.SyncToolSpecification;
import io.modelcontextprotocol.server.McpServerFeatures.SyncPromptSpecification;
import io.modelcontextprotocol.server.McpServerFeatures.SyncResourceSpecification;
import io.modelcontextprotocol.server.McpServerFeatures.SyncResourceTemplateSpecification;
import io.modelcontextprotocol.spec.McpSchema;
import io.modelcontextprotocol.spec.McpSchema.Tool;
import java.util.List;
import java.util.Map;

class Inventory {
    void register() {
        var tool = Tool.builder("lookup", Map.of("type", "object", "properties", Map.of(
                "query", Map.of("type", "string"), "limit", Map.of("type", "integer")))).build();
        var tools = SyncToolSpecification.builder().tool(tool).callHandler((exchange, request) -> null).build();
        var prompt = new SyncPromptSpecification(new McpSchema.Prompt("summarize", "Summarize",
                List.of(new McpSchema.PromptArgument("style", "Style", false))), (exchange, request) -> null);
        var resource = new SyncResourceSpecification(
                McpSchema.Resource.builder().name("catalog").uri("data://catalog").build(), (exchange, request) -> null);
        var template = new SyncResourceTemplateSpecification(
                McpSchema.ResourceTemplate.builder().name("item").uriTemplate("data://items/{id}{?locale}").build(),
                (exchange, request) -> null);
        McpServer.sync(null).serverInfo("inventory", "1.0").tools(tools).prompts(prompt).resources(resource)
                .resourceTemplates(template).build();
        Tool.builder("unregistered", Map.of()).build();
    }
}
