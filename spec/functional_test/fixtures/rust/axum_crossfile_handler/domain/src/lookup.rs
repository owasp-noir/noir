use axum::extract::Query;

#[derive(serde::Deserialize)]
pub struct Filter {
    pub term: String,
}

pub async fn lookup(_filter: Query<Filter>) {}
pub async fn preview(_filter: Query<Filter>) {}
