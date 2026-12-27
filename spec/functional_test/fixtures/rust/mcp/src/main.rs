use rmcp::{
    model::{ListResourcesResult, ListResourceTemplatesResult, Resource, ResourceTemplate},
    service::{RequestContext, RoleServer},
    handler::server::wrapper::Parameters,
    tool, tool_router, tool_handler, prompt, prompt_router, prompt_handler, ServerHandler,
};

#[derive(serde::Deserialize, schemars::JsonSchema)]
struct Search {
    #[serde(rename = "query")]
    query_text: String,
    limit: Option<usize>,
    #[serde(skip)]
    local: Option<String>,
}

#[derive(serde::Deserialize, schemars::JsonSchema)]
struct PromptArgs {
    style: String,
}

struct Inventory;

#[tool_router]
impl Inventory {
    #[tool(description = "Search, name = example", name = r#"lookup"#)]
    async fn lookup(&self, Parameters(input): Parameters<Search>) -> String {
        input.query_text
    }
}

#[prompt_router]
impl Inventory {
    #[prompt(name = "summ\u{61}rize", description = "Summarize")]
    async fn summarize(&self, Parameters(input): Parameters<PromptArgs>) -> String {
        input.style
    }
}

#[tool_handler]
#[prompt_handler]
impl ServerHandler for Inventory {
    async fn list_resources(&self, _request: Option<rmcp::model::PaginatedRequestParams>,
        _context: RequestContext<RoleServer>) -> Result<ListResourcesResult, rmcp::ErrorData> {
        Ok(ListResourcesResult {
            resources: vec![Resource::new("data://catalog", "catalog")],
            ..Default::default()
        })
    }

    async fn list_resource_templates(&self, _request: Option<rmcp::model::PaginatedRequestParams>,
        _context: RequestContext<RoleServer>) -> Result<ListResourceTemplatesResult, rmcp::ErrorData> {
        Ok(ListResourceTemplatesResult {
            resource_templates: vec![ResourceTemplate::new(r"data://items/{id}{?locale}", "item")],
            ..Default::default()
        })
    }
}
