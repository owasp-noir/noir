// No route attribute in this file: every endpoint comes from a mount.
pub mod factory;
pub mod local_type;

use rocket::fairing::AdHoc;
use rocket::fs::FileServer as Fs;
use rocket::fs::{relative, FileServer, Options};
use rocket::{Build, Rocket};
use std::path::Path;

use crate::config::{self, OTHER_DIR};

const SITE_DIR: &str = "site";

pub fn forms(rocket: Rocket<Build>) -> Rocket<Build> {
    rocket
        .mount("/literal", FileServer::from("other"))
        .mount("/relative", FileServer::from(relative!("other")))
        .mount("/qualified", rocket::fs::FileServer::from(rocket::fs::relative!("other")))
        .mount("/alias", Fs::from("other"))
        .mount("/const", FileServer::from(OTHER_DIR))
        .mount("/const-macro", FileServer::from(config::OTHER_ABS))
        .mount("/join", FileServer::from(Path::new(env!("CARGO_MANIFEST_DIR")).join("other")))
        .mount("/", FileServer::from(relative!("rootfiles")).rank(30))
        .mount("/rank", FileServer::from("other").rank(20))
        // Only the workspace root has this directory.
        .mount("/workspace", FileServer::from("assets"))
        .mount("/other-crate", FileServer::from(shared::PUBLIC_DIR))
        .mount("/linked", shared::linked())
}

pub fn options(rocket: Rocket<Build>) -> Rocket<Build> {
    rocket
        .mount("/index", FileServer::from(SITE_DIR))
        .mount("/none", FileServer::new(SITE_DIR, Options::None))
        .mount("/dot", FileServer::new(SITE_DIR, Options::Index | Options::DotFiles))
        .mount("/unknown-options", FileServer::new(SITE_DIR, config_options()))
        .mount("/one-file", FileServer::new(relative!("other/note.txt"), Options::IndexFile))
}

// The same variable name holds a different directory in each function.
pub fn local_a(rocket: Rocket<Build>) -> Rocket<Build> {
    let files = FileServer::from("other");
    rocket.mount("/let-a", files)
}

pub fn locals(rocket: Rocket<Build>) -> Rocket<Build> {
    let dir = relative!("static");
    let files = FileServer::from(dir);
    local_type::mount(local_a(rocket)).mount("/let-b", files.clone()).mount("/let-c", files)
}

pub fn stage() -> AdHoc {
    AdHoc::on_ignite("static files", |rocket| async {
        rocket.mount("/adhoc", FileServer::from("other"))
    })
}

// None of these directories or bases is certain, so none may be reported.
pub fn unresolved(rocket: Rocket<Build>) -> Rocket<Build> {
    let dir = std::env::var("STATIC_DIR").unwrap_or_else(|_| "other".to_string());
    let base = std::env::var("BASE").unwrap_or_default();
    let mut changed = "other";
    changed = "static";
    #[cfg(debug_assertions)]
    let profile = "other";
    #[cfg(not(debug_assertions))]
    let profile = "static";
    rocket
        .mount("/env", FileServer::from(dir))
        .mount([base.as_str(), "/env-base"].concat(), FileServer::from("other"))
        .mount("/changed", FileServer::from(changed))
        .mount("/profile", FileServer::from(profile))
        .mount("/both", FileServer::from("both"))
        .mount("/outside", FileServer::from("../../rocket_mount/src"))
        .mount("/library", shared::linked_either())
        .mount("/per-profile", factory::per_profile())
        .mount("/either", factory::either(true))
        .mount("/chosen", factory::chosen(true))
        .mount("/matched", factory::matched(true))
        .mount("/no-index-file", FileServer::from("other/note.txt"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn client() -> Rocket<Build> { rocket::build().mount("/test", FileServer::from("other")) }
}

fn config_options() -> Options { Options::Index }
