// A sibling crate that does not depend on actix-web: the route-looking
// attribute below is text in its own DSL, not an actix endpoint.
#[get("/stray")]
async fn stray() -> HttpResponse {
    HttpResponse::Ok().finish()
}

pub fn build() -> App {
    App::new()
        .route("/stray-too", get().to(stray))
        // This unresolved route-looking registration is in a sibling crate
        // with no actix-web dependency. It must not prefix `src::real` in the
        // app crate just because both live under the same Cargo workspace.
        .service(web::scope("/ghost").service(src::real))
}
