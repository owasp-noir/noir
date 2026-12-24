use actix_web::{get, HttpResponse};

#[get("/live")]
async fn live() -> HttpResponse { HttpResponse::Ok().finish() }

async fn handler() -> HttpResponse { HttpResponse::Ok().finish() }

#[cfg(all(feature = r#"value", test, "tail"#))]
#[get("/optional")]
async fn optional() -> HttpResponse { HttpResponse::Ok().finish() }

#[cfg(test,)]
#[get("/trailing-hidden")]
async fn trailing() -> HttpResponse { HttpResponse::Ok().finish() }

#[cfg(test)]
#[doc = concat! {"test helper"}]
#[get("/documented-hidden")]
async fn documented() -> HttpResponse { HttpResponse::Ok().finish() }

#[cfg(test)]
mod hidden {
    fn routes() {
        let crab = '🦀';
        let quote = '"';
        actix_web::App::new().route("/unicode-hidden", actix_web::web::get().to(super::handler));
    }
}

#[cfg(test)]
fn generic_routes<T>() where T: Send, T: Sync {
    actix_web::App::new().route("/where-hidden", actix_web::web::get().to(handler));
}

#[get("/attribute-order-hidden")]
#[cfg(test)]
async fn attribute_order() -> HttpResponse { HttpResponse::Ok().finish() }

fn main() {}
