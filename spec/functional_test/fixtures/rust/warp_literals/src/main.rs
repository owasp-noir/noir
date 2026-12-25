use warp::Filter;

fn routes() {
    let _users = warp::path!(r#"users"# / u32).and(warp::get()).map(|id| id);
    let _items = warp::path(r"items").and(warp::post()).map(|| "created");
}
