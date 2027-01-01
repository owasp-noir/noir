// Loops whose rows cannot be paired with a mount for certain. The handlers
// keep their attribute path and no row's base is reported.
use rocket::{get, routes, Build, Rocket, Route};

type App = Rocket<Build>;

const BASES: [&str; 1] = ["/never-module"];

#[get("/skipped")]
fn skipped() {}
#[get("/mutated")]
fn mutated() {}
#[get("/filtered")]
fn filtered() {}
#[get("/stopped")]
fn stopped() {}
#[get("/shadowed")]
fn shadowed() {}
#[get("/guarded")]
fn guarded() {}
#[get("/formatted")]
fn formatted() {}
#[get("/picked")]
fn picked() {}
#[get("/repeated")]
fn repeated() {}
#[get("/passed")]
fn passed() {}
#[get("/segment-filtered")]
fn segment_filtered() {}
#[get("/segment-guarded")]
fn segment_guarded() {}

pub fn mount(mut app: App) -> App {
    for (base, routes) in [("/never-skip-a", routes![skipped]), ("/never-skip-b", routes![skipped])] {
        if base.ends_with("-b") {
            continue;
        }
        app = app.mount(base, routes);
    }
    let mut groups = vec![("/never-mut-a", routes![mutated]), ("/never-mut-b", routes![mutated])];
    groups.pop();
    for (base, routes) in groups {
        app = app.mount(base, routes);
    }
    let groups = [("/never-filter-a", routes![filtered]), ("/never-filter-b", routes![filtered])];
    for (base, routes) in groups.into_iter().filter(|(base, _)| !base.ends_with("-b")) {
        app = app.mount(base, routes);
    }
    for (base, routes) in [("/never-stop-a", routes![stopped]), ("/never-stop-b", routes![stopped])] {
        app = app.mount(base, routes);
        break;
    }
    for base in ["/never-shadow"] {
        let base = base.replace("never", "other");
        app = app.mount(base, routes![shadowed]);
    }
    for (base, routes) in [("/never-guard-a", routes![guarded]), ("/never-guard-b", routes![guarded])] {
        if base.ends_with("-a") {
            app = app.mount(base, routes);
        }
    }
    for version in ["v1", "v2"] {
        app = app.mount(format!("/never-format/{version}"), routes![formatted]);
    }
    for base in ["/never-pick-a", "/never-pick-b"] {
        app = app.mount(base, pick(base));
    }
    for base in ["/never-repeat"; 0] {
        app = app.mount(base, routes![repeated]);
    }
    // The unknown segment must not be left out of the joined base.
    for base in ["/a", "/b"].into_iter().filter(|base| *base != "/b") {
        app = app.mount(["/never-concat", base].concat(), routes![segment_filtered]);
    }
    for (base, enabled) in [("/a", true), ("/b", false)] {
        if enabled {
            app = app.mount(["/never-concat", base].concat(), routes![segment_guarded]);
        }
    }
    parameter(app, vec!["/real"])
}

fn pick(base: &str) -> Vec<Route> {
    if base.ends_with("-a") { routes![picked] } else { vec![] }
}

// The parameter hides the module constant of the same name.
#[allow(non_snake_case)]
fn parameter(mut app: App, BASES: Vec<&str>) -> App {
    for base in BASES {
        app = app.mount(base, routes![passed]);
    }
    app
}
