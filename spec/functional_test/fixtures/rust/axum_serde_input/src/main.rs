use axum::{Router, routing::get, extract::Query};
use serde::Deserialize;

type Route = &'static str;
const SEARCH: Route = "/alias";

#[derive(Deserialize)]
struct Input {
    #[serde(rename = "term", alias = "q")]
    query: String,
}

#[derive(Deserialize)]
#[serde(transparent)]
struct Transparent {
    input: Input,
    #[serde(skip)]
    marker: (),
}

#[derive(Deserialize)]
#[serde(from = "Input")]
struct Converted { internal: String }
impl From<Input> for Converted {
    fn from(input: Input) -> Self { Self { internal: input.query } }
}

#[derive(Deserialize)]
#[serde(try_from = "Input")]
struct Checked { internal: String }
impl TryFrom<Input> for Checked {
    type Error = String;
    fn try_from(input: Input) -> Result<Self, Self::Error> {
        Ok(Self { internal: input.query })
    }
}

async fn search(Query(_): Query<Input>) -> &'static str { "ok" }
async fn transparent(Query(_): Query<Transparent>) -> &'static str { "ok" }
async fn converted(Query(_): Query<Converted>) -> &'static str { "ok" }
async fn checked(Query(_): Query<Checked>) -> &'static str { "ok" }

fn app() -> Router {
    Router::new()
        .route(SEARCH, get(search))
        .route("/transparent", get(transparent))
        .route("/converted", get(converted))
        .route("/checked", get(checked))
}
fn main() { let _ = app(); }
