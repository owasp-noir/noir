// Tables and handlers used by the loops of loops.rs.
use rocket::{get, routes, Route};

pub const NAMED: &str = "/named-a";

#[get("/named-one")]
pub fn named_one() {}
#[get("/named-two")]
pub fn named_two() {}
#[get("/named-three")]
fn named_three() {}
#[get("/static-one")]
fn static_one() {}
#[get("/static-two")]
fn static_two() {}
#[get("/factory-one")]
fn factory_one() {}
#[get("/factory-two")]
fn factory_two() {}

pub fn named_routes() -> Vec<Route> { routes![named_three] }
fn first() -> Vec<Route> { routes![static_one] }
fn second() -> Vec<Route> { routes![static_two] }

pub static TABLE: [(&str, fn() -> Vec<Route>); 2] = [("/static-a", first), ("/static-b", second)];

pub fn groups() -> Vec<(&'static str, Vec<Route>)> {
    vec![("/factory-a", routes![factory_one]), ("/factory-b", routes![factory_two])]
}
