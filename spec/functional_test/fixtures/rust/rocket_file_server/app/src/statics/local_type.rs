// A project type of the same name serves no files from disk.
use rocket::{get, routes, Build, Rocket, Route};

pub struct FileServer;

impl FileServer {
    pub fn from(_dir: &str) -> Vec<Route> { routes![page] }
}

#[get("/page")]
fn page() -> &'static str { "page" }

pub fn mount(rocket: Rocket<Build>) -> Rocket<Build> {
    rocket.mount("/local-type", FileServer::from("other"))
}
