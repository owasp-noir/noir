use std::collections::HashMap;
use tide::Request;

async fn h(_: Request<()>) -> tide::Result { Ok("ok".into()) }

fn configure(app: &mut tide::Server<()>) {
    let mut route = app.at("/health");
    route.get(h);
}

fn main() {
    let mut app = tide::new();
    configure(&mut app);
    let mut route = app.at("/root");
    route.put(h);
    {
        let mut other = tide::new();
        let mut route = other.at("/inner");
        route.post(h);
    }
    #[cfg(test)]
    let mut route = app.at("/test");
    route.delete(h);
    let _lookup = |route: HashMap<String, u8>| route.get("key").copied();
    let route = HashMap::<String, u8>::new();
    route.get("key");

    let mut api = tide::new();
    let mut users = tide::new();
    let mut item = users.at("/:id");
    item.get(h);
    let mut item = item.at("/avatar");
    item.put(h);
    let mut group = api.at("/v1");
    group.at("/users").nest(users);
    let moved = api;
    let mut prefix = app.at("/api");
    prefix.nest(moved);

    app.at("/public").nest({
        let mut api = tide::new();
        api.at("/index").get(h);
        api
    });
}
