fn routes() {
    let mut app = tide::new();
    app.at("/live").get(handler);
}

#[cfg(all(feature = r#"value", test, "tail"#))]
fn optional_routes() {
    let mut app = tide::new();
    app.at("/optional").get(handler);
}

#[cfg(test,)]
fn trailing_comma() {
    let mut app = tide::new();
    app.at("/trailing-hidden").get(handler);
}

#[cfg(test)]
#[doc = concat! {"test helper"}]
fn documented() {
    let mut app = tide::new();
    app.at("/documented-hidden").get(handler);
}

#[cfg(test)]
fn unicode_char() {
    let crab = '🦀';
    let quote = '"';
    let mut app = tide::new();
    app.at("/unicode-hidden").get(handler);
}

async fn handler(_: tide::Request<()>) -> tide::Result { Ok("ok".into()) }

#[cfg(test)]
fn generic_routes<T>() where T: Send, T: Sync {
    let mut app = tide::new();
    app.at("/where-hidden").get(handler);
}

#[cfg(test)]
fn array_routes(_: [u8; (1 < 2) as usize]) -> [u8; (1 < 2) as usize] {
    let mut app = tide::new();
    app.at("/array-hidden").get(handler);
    [0]
}

fn main() {}
