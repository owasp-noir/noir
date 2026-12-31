use dioxus::prelude::*;
#[get(r#"/raw/{id}?page"#)]
async fn raw(id: u32, page: u32) {}
#[post("/esc\u{61}ped/{id}?q")]
async fn escaped(id: u32, q: String, body: String) {}
#[get(r##"/comma,"part"/{id}"##)]
async fn comma(id: u32) {}
#[r#post("/raw-attr")]
async fn raw_attribute(body: String) {}
#[post("/unicode")]
async fn unicode(이름: String) {}
#[server]
async fn r#match(body: String) {}
#[get("/continued/\
    path")]
async fn continued() {}
#[get(DYNAMIC)]
async fn unresolved() {}
