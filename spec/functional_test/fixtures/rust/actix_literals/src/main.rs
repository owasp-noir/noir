use actix_web::{get, route, web, App};

#[get(r#"/users/{id:\d+}"#, name = "profile")]
async fn user() -> &'static str { "ok" }

#[route(r"/ping", method = r"GET", method = "PO\x53T")]
async fn ping() -> &'static str { "ok" }

async fn health() -> &'static str { "ok" }

fn routes() {
    App::new()
        .service(web::scope(r#"/api"#).service(user).service(ping))
        .service(web::resource([r"/ready", "/l\u{6_9}ve"]).route(web::get().to(health)))
        .route("/it\x65ms/\x7bkey\x7d", web::get().to(health));
}
