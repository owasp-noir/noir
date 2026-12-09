use actix_web::{get, HttpResponse};

#[get("/real")]
pub async fn real() -> HttpResponse {
    HttpResponse::Ok().finish()
}
