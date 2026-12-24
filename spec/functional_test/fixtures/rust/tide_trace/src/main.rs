async fn handler(_: tide::Request<()>) -> tide::Result {
    Ok("ok".into())
}

fn main() {
    let mut app = tide::new();
    app.at("/direct").trace(handler);
    let mut route = app.at("/bound");
    route.trace(handler);
    app.at("/tunnel").connect(handler);
    // app.at("/commented").trace(handler);
}
