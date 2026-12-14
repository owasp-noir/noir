mod consts;
mod handlers;

use actix_web::{get, web, App, HttpResponse, HttpServer};
use consts::ITEM_PATH;

const API_PREFIX: &str = "/svc";
const HEALTH: &str = "/health";

#[get("/ping")]
async fn ping() -> HttpResponse { HttpResponse::Ok().finish() }

#[get("/neg")]
async fn neg() -> HttpResponse { HttpResponse::Ok().finish() }

async fn list() -> HttpResponse { HttpResponse::Ok().finish() }
async fn item() -> HttpResponse { HttpResponse::Ok().finish() }
async fn health() -> HttpResponse { HttpResponse::Ok().finish() }

#[actix_web::main]
async fn main() -> std::io::Result<()> {
    HttpServer::new(|| {
        App::new()
            .service(web::scope(API_PREFIX).service(ping))
            .service(web::scope(consts::V1).service(web::scope(consts::USERS).route("/list", web::get().to(list))))
            .service(web::resource(ITEM_PATH).route(web::get().to(item)))
            .service(web::scope(crate::consts::REMOTE).service(handlers::remote))
            .route(HEALTH, web::get().to(health))
            .service(web::scope(consts::JOINED).service(neg))
    })
    .bind("127.0.0.1:8080")?
    .run()
    .await
}
