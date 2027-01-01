use rocket::fs::FileServer;

// A binary runs in its own directory, which has no `static`; `app/static` is
// not its directory.
#[rocket::launch]
fn worker() -> _ {
    rocket::build().mount("/worker", FileServer::from("static"))
}
