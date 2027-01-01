use rocket::fs::{relative, FileServer};

pub fn assets() -> FileServer {
    FileServer::from(relative!("other"))
}

#[cfg(debug_assertions)]
pub fn per_profile() -> FileServer { FileServer::from(relative!("other")) }
#[cfg(not(debug_assertions))]
pub fn per_profile() -> FileServer { FileServer::from(relative!("static")) }

// The one server another helper returns.
pub fn forwarded() -> FileServer {
    let _unused = prod();
    let files = assets();
    files.rank(20)
}

fn prod() -> FileServer { FileServer::from(relative!("static")) }

pub fn chosen(dev: bool) -> FileServer {
    if dev { assets() } else { prod() }
}

pub fn matched(dev: bool) -> FileServer {
    let files = match dev { true => assets(), false => prod() };
    files
}

pub fn either(dev: bool) -> FileServer {
    if dev { return FileServer::from(relative!("other")); }
    FileServer::from(relative!("static"))
}
