use axum::{routing::{get, post}, Router};

async fn h() {}

fn first() -> Router {
    let routes = Router::new().route("/one", get(h));
    Router::new().nest("/a", routes)
}

fn second() -> Router {
    let routes = Router::new().route("/two", post(h));
    let routes = Router::new().nest("/v2", routes);
    let alias = routes;
    Router::new().nest("/b", alias)
}

fn main() {
    let _app = first().merge(second());
}
