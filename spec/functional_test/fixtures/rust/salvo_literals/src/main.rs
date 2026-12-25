use salvo::prelude::*;

// const API: &str = "docs/";
const API: &str = r#"api/"#;
const HEALTH: &str = "he\x61lth";

#[handler]
async fn show(req: &mut Request) {
    let _ = req.query::<String>(r"page");
}

fn users() -> Router {
    Router::with_path("users").get(show)
}

fn app() -> Router {
    Router::with_path(API.to_owned() + "v1")
        .push(users())
        .push(Router::with_path(HEALTH).get(show))
}
