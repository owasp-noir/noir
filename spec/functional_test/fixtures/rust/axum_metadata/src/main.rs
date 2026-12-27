use axum::{extract::Query, routing::{get, post}, Json, Router};
use serde::{Deserialize, Serialize};

#[path = r#"routes  v1.rs"#]
mod r#type;
use r#type::ROOT;

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Search {
    #[serde(skip_serializing_if = "skip")]
    first_name: String,
    #[serde(rename = r#"wire-name"#)]
    raw_name: String,
    #[serde(rename = "escaped\u{2d}name")]
    escaped: String,
    #[serde(skip_serializing)]
    inbound_only: String,
    #[serde(skip_deserializing)]
    internal: String,
    #[serde(flatten)]
    paging: Paging,
}

fn skip(_: &String) -> bool { false }

#[derive(Deserialize, Serialize)]
struct Paging { offset: u32 }

#[derive(Deserialize, Serialize)]
struct Payload {
    #[serde(rename(serialize = "output", deserialize = r#"input"#))]
    value: String,
}

async fn search(_: Query<Search>) {}
async fn submit(_: Json<Payload>) {}

fn api() -> Router {
    Router::new().route("/search", get(search)).route("/submit", post(submit))
}

fn app() -> Router { Router::new().nest(ROOT, api()) }

// A line comment in cfg must not expose the test-only prefix.
#[cfg(all( // only tests
    test))]
const UNUSED: &str = "/test-only";
