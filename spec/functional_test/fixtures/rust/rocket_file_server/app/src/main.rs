#[macro_use]
extern crate rocket;

mod config;
mod statics;

use rocket::fs::FileServer;

#[get("/status")]
fn status() -> &'static str { "ok" }

#[get("/info")]
fn info() -> &'static str { "info" }

// An attribute route outranks the file of the same URL.
#[get("/note.txt")]
fn note() -> &'static str { "handler" }

#[launch]
fn app() -> _ {
    let app = rocket::build()
        .mount("/", routes![status])
        .mount("/public", FileServer::from(concat!(env!("CARGO_MANIFEST_DIR"), "/static")))
        .mount("/beside", routes![info, note])
        .mount("/beside", FileServer::from("other"))
        .mount("/helper", statics::factory::assets())
        .mount("/forwarded", statics::factory::forwarded())
        .attach(statics::stage());
    statics::unresolved(statics::locals(statics::options(statics::forms(app))))
}
