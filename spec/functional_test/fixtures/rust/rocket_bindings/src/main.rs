#[macro_use]
extern crate rocket;

#[get("/out")]
fn outer() {}

#[post("/in")]
fn inner() {}

#[get("/leaf")]
fn leaf() {}

fn bundle() -> Vec<rocket::Route> {
    #[cfg(test)]
    let _test = routes![inner];
    routes![leaf]
}

#[launch]
fn rocket() -> _ {
    let routes = routes![outer];
    let app = {
        let routes = routes![inner];
        let moved = routes;
        rocket::build().mount("/inner", moved)
    };
    #[cfg(test)]
    let routes = routes![inner];
    let handlers = bundle();
    app.mount("/outer", routes).mount("/api", handlers)
}
