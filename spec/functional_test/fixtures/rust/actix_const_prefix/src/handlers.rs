use actix_web::{get, HttpResponse};

#[get("/r")]
pub async fn remote() -> HttpResponse { HttpResponse::Ok().finish() }
