#[macro_use]
extern crate rocket;

#[get(r#"/items/<id>"#, format = "json")]
fn item(id: u32) -> String { id.to_string() }

#[route(POST, format = "json", uri = r"/save", data = r#"<body>"#)]
fn save(body: String) -> String { body }

#[launch]
fn rocket() -> _ {
    rocket::build().mount(r"/api", routes![item, save])
}
