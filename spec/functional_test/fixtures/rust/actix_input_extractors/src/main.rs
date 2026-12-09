use actix_multipart::form::{tempfile::TempFile, MultipartForm};
use actix_web::{post, put, HttpResponse};
use actix_web_validator as valid;
use serde::Deserialize;

#[derive(Deserialize)]
struct SnapshotRecover {
    location: String,
    checksum: Option<String>,
    api_key: Option<String>,
}

#[put("/snapshots/recover")]
async fn recover(request: valid::Json<SnapshotRecover>) -> HttpResponse {
    let _body = request.into_inner();
    HttpResponse::Ok().finish()
}

#[derive(MultipartForm)]
struct SnapshottingForm {
    snapshot: TempFile,
}

#[post("/snapshots/upload")]
async fn upload(form: MultipartForm<SnapshottingForm>) -> HttpResponse {
    let _body = form.into_inner();
    HttpResponse::Ok().finish()
}
