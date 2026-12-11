mod alt;
mod consts;
mod panel;

use axum::{extract::Path, routing::get, Router};
use consts::ADMIN_PREFIX;
use consts::RENAMED_PREFIX as RP;
use tower_http::services::ServeDir;

const LOCAL_PREFIX: &str = "/local";
const SHADOWED: &str = "/top";
// cfg twins: which one applies is unknown, so neither is used.
#[cfg(feature = "v2")]
const TWIN: &str = "/twin-v2";
#[cfg(not(feature = "v2"))]
const TWIN: &str = "/twin";

async fn h() -> &'static str { "ok" }
async fn thing(Path(tid): Path<String>) -> String { tid }

fn v1_routes() -> Router {
    Router::new()
        .route("/ping", get(h))
        .route("/things/{tid}", get(thing))
}

fn local_routes() -> Router { Router::new().route("/a", get(h)) }
fn admin_routes() -> Router { Router::new().route("/stats", get(h)) }
fn inner_routes() -> Router { Router::new().route("/leaf", get(h)) }
fn alt_routes() -> Router { Router::new().route("/alt-ping", get(h)) }
fn renamed_routes() -> Router { Router::new().route("/r", get(h)) }
fn chained_routes() -> Router { Router::new().route("/c", get(h)) }
fn static_routes() -> Router { Router::new().route("/st", get(h)) }
fn joined_routes() -> Router { Router::new().route("/j", get(h)) }
fn dyn_routes() -> Router { Router::new().route("/d", get(h)) }
fn assoc_routes() -> Router { Router::new().route("/s", get(h)) }
fn shadow_routes() -> Router { Router::new().route("/sh", get(h)) }
fn twin_routes() -> Router { Router::new().route("/t", get(h)) }

fn app() -> Router {
    // Shadows the top-level SHADOWED inside this block.
    const SHADOWED: &str = "/inner-shadow";
    let users = Router::new().route("/{id}", get(h));
    let dyn_prefix = format!("/dyn{}", 1);
    Router::new()
        .nest("/users", users)
        .nest(consts::API_PREFIX, v1_routes())
        .nest(LOCAL_PREFIX, local_routes())
        .nest(ADMIN_PREFIX, admin_routes())
        .nest(consts::PANEL_PREFIX, panel::routes())
        .route(consts::HEALTH_PATH, get(h))
        .nest_service(consts::ASSETS_PREFIX, ServeDir::new("assets"))
        .nest(consts::OUTER, Router::new().nest(consts::INNER, inner_routes()))
        .nest(alt::API_PREFIX, alt_routes())
        .nest(RP, renamed_routes())
        .nest(consts::CHAINED, chained_routes())
        .nest(crate::consts::STATIC_PREFIX, static_routes())
        .nest(consts::JOINED, joined_routes())
        .nest(&dyn_prefix, dyn_routes())
        .nest(consts::Cfg::PREFIX, assoc_routes())
        .nest(SHADOWED, shadow_routes())
        .nest(TWIN, twin_routes())
}

#[tokio::main]
async fn main() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:3000").await.unwrap();
    axum::serve(listener, app()).await.unwrap();
}
