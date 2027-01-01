// CARGO_MANIFEST_DIR is this crate's directory, also when app mounts it.
pub const PUBLIC_DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/public");

// A library runs in the directory of the crate that links it. Only app has
// static, while rootfiles exists in both crates and stays unresolved.
pub fn linked() -> rocket::fs::FileServer { rocket::fs::FileServer::from("static") }
pub fn linked_either() -> rocket::fs::FileServer { rocket::fs::FileServer::from("rootfiles") }
