use poem::{get, handler, Route};
use poem_openapi::{OpenApi, payload::PlainText};

#[handler]
fn status() -> &'static str { "ok" }

struct Api;
#[OpenApi]
impl Api {
    #[oai(path = r#"/pets"#, method = r"post")]
    async fn pets(&self) -> PlainText<String> { PlainText("ok".into()) }
}

fn app() -> Route {
    Route::new().nest(r"/api", Route::new().at(r#"/status"#, get(status)))
}
