mod paths;
use axum::{routing::get, Router};
use paths::PREFIX;

async fn h() -> &'static str { "ok" }

fn app() -> Router {
    Router::new()
        .nest(PREFIX, Router::new().route(r#"/item/{id}"#, get(h)))
        .route(paths::HEALTH, get(h))
        .route("/sta\
            tus", get(h))
}
