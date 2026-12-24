#[rocket::get("/live")]
fn live() -> &'static str { "ok" }

#[rocket::get("/attribute-before-hidden")]
#[cfg(test)]
fn before() -> &'static str { "ok" }

#[cfg(test)]
#[rocket::get("/attribute-after-hidden")]
fn after() -> &'static str { "ok" }

fn main() {}
