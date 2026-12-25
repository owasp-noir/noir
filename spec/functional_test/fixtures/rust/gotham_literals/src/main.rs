use gotham::router::builder::*;

fn router(prefix: &str) {
    build_simple_router(|route| {
        route.scope(prefix, |sub| {
            sub.get("/child").to(index);
        });
        route.scope(r"/api", |sub| {
            sub.get(r#"/status"#).to(index);
        });
    });
}
