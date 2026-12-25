async fn show(req: tide::Request<()>) -> tide::Result {
    let _ = req.header(r#"X-Trace"#);
    let _ = req.cookie("s\x69d");
    Ok("ok".into())
}

fn routes(version: u32) {
    let mut app = tide::new();
    app.at(/* base */ r#"/api"#).at(r"/users/:id").get(show);
    app.at(&("/plain".to_owned())).get(show);
    app.at(&format!("/dynamic/{}", version)).get(show);
}
