use poem::{get, handler, Route};
use poem_openapi::{OpenApi, OpenApiService};

#[handler]
fn h() -> String { "ok".into() }

struct First;
#[OpenApi]
impl First {
    #[oai(path = "/one", method = "get")]
    async fn one(&self) {}
}

struct Second;
#[OpenApi]
impl Second {
    #[oai(path = "/two", method = "post")]
    async fn two(&self) {}
}

fn other() -> Route {
    let service = OpenApiService::new(Second, "Second", "1");
    Route::new().nest("/second", service)
}

fn main() {
    let routes = Route::new().at("/outside", get(h));
    {
        let routes = Route::new().at("/inside", get(h));
        let inner = routes;
        let _inner_app = Route::new().nest("/inner", inner);
    }
    #[cfg(test)]
    let _test_app = Route::new().nest("/test", routes);
    let service = OpenApiService::new(First, "First", "1").server("/first");
    let ui = service.swagger_ui();
    let alias = service;
    let _app = Route::new()
        .nest("/outer", routes)
        .nest("/first", alias)
        .nest("/docs", ui);
    let _other = other();
}
