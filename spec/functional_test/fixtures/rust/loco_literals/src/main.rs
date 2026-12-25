use loco_rs::prelude::*;

async fn ping() -> &'static str { "ok" }

fn routes() -> Routes {
    Routes::new().prefix(r"/api").add(r#"/ping"#, get(ping))
}
