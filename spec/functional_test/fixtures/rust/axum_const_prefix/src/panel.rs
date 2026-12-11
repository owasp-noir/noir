use axum::{routing::get, Router};

async fn panel_home() -> &'static str { "panel" }

pub fn routes() -> Router {
    Router::new().route("/home", get(panel_home))
}
