use axum::{
    routing::{get, post, trace, MethodRouter},
    Router,
};

async fn h() -> &'static str { "ok" }

fn login_routes() -> MethodRouter {
    post(h)
}

fn logout_routes() -> MethodRouter {
    return get(h).delete(h);
}

fn deeply_aliased_routes() -> MethodRouter {
    let first = post(h);
    let second = first;
    let third = second;
    let fourth = third;
    let fifth = fourth;
    fifth
}

fn get_routes() -> Router {
    let routes = get(h);
    Router::new().route("/same-name-get", routes)
}

fn post_routes() -> Router {
    let routes = post(h);
    Router::new().route("/same-name-post", routes)
}

fn nested_scope_routes() -> Router {
    let routes = get(h);
    Router::new()
        .route("/outer-scope", routes)
        .merge({
            let routes = post(h);
            Router::new().route("/inner-scope", routes)
        })
}

fn app() -> Router {
    let submit = post(h);
    let both = get(h).put(h);
    Router::new()
        .route("/trace", trace(h))
        .route("/submit", submit)
        .route("/both", both)
        .route("/login", login_routes())
        .route("/logout", logout_routes())
        .route("/deep-alias", deeply_aliased_routes())
        .merge(get_routes())
        .merge(post_routes())
        .merge(nested_scope_routes())
}
