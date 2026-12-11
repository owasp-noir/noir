pub const API_PREFIX: &str = "/api/v1";
pub const ADMIN_PREFIX: &str = "/admin";
pub const PANEL_PREFIX: &str = "/panel";
pub const HEALTH_PATH: &str = "/healthz";
pub const ASSETS_PREFIX: &str = "/assets";
pub const OUTER: &str = "/outer";
pub const INNER: &str = "/inner";
pub const RENAMED_PREFIX: &str = "/renamed";
pub const BASE: &str = "/base";
pub const CHAINED: &str = BASE;
pub static STATIC_PREFIX: &'static str = "/stat";
// Not a plain literal: left unresolved.
pub const JOINED: &str = concat!("/jo", "ined");
pub struct Cfg;
impl Cfg {
    pub const PREFIX: &'static str = "/assoc";
}
