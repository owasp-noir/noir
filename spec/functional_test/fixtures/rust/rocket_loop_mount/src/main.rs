#[macro_use]
extern crate rocket;

mod loops;
mod tables;
mod unresolved;

#[get("/status")]
fn status() -> &'static str { "ok" }

#[get("/features/<id>")]
fn features(id: u32) -> String { format!("{id}") }

#[get("/about")]
fn about() -> &'static str { "about" }

#[launch]
fn rocket() -> _ {
    let groups = [("/v1", routes![status])];
    let mut app = rocket::build().mount("/plain", routes![about]);
    for (base, routes) in groups {
        app = app.mount(base, routes);
    }
    for (base, routes) in [("/v2", features_routes())] {
        app = app.mount(base, routes);
    }
    unresolved::mount(loops::mount(app))
}

fn features_routes() -> Vec<rocket::Route> { routes![features] }
