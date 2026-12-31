use leptos::prelude::*;
#[leptos /* module */ :: /* macro */ server(endpoint = "commented")]
async fn commented(term: String) -> Result<(), ServerFnError> { Ok(()) }
