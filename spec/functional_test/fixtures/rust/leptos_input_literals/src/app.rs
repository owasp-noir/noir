use leptos::prelude::*;
mod get { pub use server_fn::codec::PostUrl; }
#[server(prefix = r#"/raw"#, endpoint = "lookup")]
async fn raw(term: String) -> Result<(), ServerFnError> { Ok(()) }
#[server(prefix = "/esc\u{61}ped", endpoint = "list")]
async fn escaped(term: String) -> Result<(), ServerFnError> { Ok(()) }
#[server(prefix = r##"/comma,"part""##, endpoint = "list")]
async fn comma(term: String) -> Result<(), ServerFnError> { Ok(()) }
#[r#server(endpoint = "raw_attr")]
async fn raw_attribute(term: String) -> Result<(), ServerFnError> { Ok(()) }
#[server(name = TypeInput)]
async fn r#type(term: String) -> Result<(), ServerFnError> { Ok(()) }
#[server(endpoint = "unicode")]
async fn unicode(이름: String) -> Result<(), ServerFnError> { Ok(()) }
#[server(endpoint = "codec", input = get::PostUrl)]
async fn codec(term: String) -> Result<(), ServerFnError> { Ok(()) }
#[server(prefix = DYNAMIC)]
async fn unresolved(term: String) -> Result<(), ServerFnError> { Ok(()) }
