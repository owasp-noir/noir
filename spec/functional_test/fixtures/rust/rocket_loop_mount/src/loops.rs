// One function per way to iterate a mount table.
use rocket::{get, http::Method, route::Handler, routes, Build, Rocket, Route};

use crate::tables::{self, named_one, NAMED, TABLE};

type App = Rocket<Build>;

const LOCAL: &str = "/named-b";

#[get("/inline-one")]
fn inline_one() {}
#[get("/inline-two")]
fn inline_two() {}
#[get("/health")]
fn health() {}
#[get("/vec-one")]
fn vec_one() {}
#[get("/vec-two")]
fn vec_two() {}
#[get("/ref-one")]
fn ref_one() {}
#[get("/ref-two")]
fn ref_two() {}
#[get("/ping")]
fn ping_first() {}
#[get("/ping")]
fn ping_second() {}
#[get("/fold-one")]
fn fold_one() {}
#[get("/fold-two")]
fn fold_two() {}
#[get("/nest-one")]
fn nest_one() {}
#[get("/nest-two")]
fn nest_two() {}
#[get("/beside")]
fn beside() {}
#[get("/index-one")]
fn index_one() {}
#[get("/index-two")]
fn index_two() {}
#[get("/concat")]
fn concat() {}
#[get("/partial-one")]
fn partial_one() {}
#[get("/partial-two")]
fn partial_two() {}

pub fn mount(app: App) -> App {
    let app = named(borrowed(vectors(bases(inline(app)))));
    let app = twin_second(twin_first(factory(statics(app))));
    partial(manual(concatenated(indexed(ordinary(nested(fold(app)))))))
}

fn inline(mut app: App) -> App {
    for (base, routes) in [("/inline-a", routes![inline_one]), ("/inline-b", routes![inline_two])] {
        app = app.mount(base, routes);
    }
    app
}

fn bases(mut app: App) -> App {
    for base in ["/bases-a", #[cfg(test)] "/bases-test", "/bases-b"] {
        app = app.mount(base, routes![health]);
    }
    app
}

fn vectors(mut app: App) -> App {
    let groups = vec![("/vec-a", routes![vec_one]), ("/vec-b", routes![vec_two])];
    for (base, routes) in groups {
        app = app.mount(base, routes);
    }
    app
}

fn borrowed(mut app: App) -> App {
    let groups = [("/ref-a", routes![ref_one]), ("/ref-b", routes![ref_two])];
    for (base, routes) in groups.iter() {
        app = app.mount(*base, routes.clone());
    }
    app
}

fn named(mut app: App) -> App {
    let first = routes![named_one];
    let groups = [(NAMED, first), (LOCAL, routes![tables::named_two]), ("/named-c", tables::named_routes())];
    for (base, routes) in groups {
        app = app.mount(base, routes);
    }
    app
}

fn statics(mut app: App) -> App {
    for (base, collect) in TABLE {
        app = app.mount(base, collect());
    }
    app
}

fn factory(mut app: App) -> App {
    for (base, routes) in tables::groups() {
        app = app.mount(base, routes);
    }
    app
}

// Two functions use the same names for different tables.
fn twin_first(mut app: App) -> App {
    let groups = [("/twin-a", routes![ping_first])];
    for (base, routes) in groups {
        app = app.mount(base, routes);
    }
    app
}

fn twin_second(mut app: App) -> App {
    let groups = [("/twin-b", routes![ping_second])];
    for (base, routes) in groups {
        app = app.mount(base, routes);
    }
    app
}

fn fold(app: App) -> App {
    [("/fold-a", routes![fold_one]), ("/fold-b", routes![fold_two])]
        .into_iter()
        .fold(app, |app, (base, routes)| app.mount(base, routes))
}

fn nested(mut app: App) -> App {
    for base in ["/nest-a", "/nest-b"] {
        for routes in [routes![nest_one], routes![nest_two]] {
            app = app.mount(base, routes);
        }
    }
    app
}

fn ordinary(app: App) -> App {
    let mut app = app.mount("/beside-direct", routes![beside]);
    for (base, routes) in [("/beside-loop", routes![beside])] {
        app = app.mount(base, routes);
    }
    app
}

fn indexed(mut app: App) -> App {
    let groups = [("/index-a", routes![index_one]), ("/index-b", routes![index_two])];
    for group in groups {
        app = app.mount(group.0, group.1);
    }
    app
}

fn concatenated(mut app: App) -> App {
    for base in ["/a", "/b"] {
        app = app.mount(["/concat", base].concat(), routes![concat]);
    }
    app
}

fn manual(mut app: App) -> App {
    for base in ["/manual-a", "/manual-b"] {
        app = app.mount(base, vec![Route::new(Method::Post, "/job", job())]);
    }
    app
}

fn job() -> impl Handler { rocket::fs::FileServer::from(".") }

// The first base is only known at run time.
fn partial(mut app: App) -> App {
    let runtime = std::env::var("BASE").unwrap_or_default();
    for (base, routes) in [(runtime.as_str(), routes![partial_one]), ("/partial-b", routes![partial_two])] {
        app = app.mount(base, routes);
    }
    app
}
