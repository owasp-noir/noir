pub mod items;
pub mod other;
pub mod settings;

use actix_web::HttpResponse;

#[routes /* route table */ :: routes(
    routes(
        "/health" => get(health),
        // The rest is mounted per module: "/commented" => get(nope),
        "/items" => sub(items /* scope */ :: ItemsApi),
        "/other" => sub(other::ItemsApi),
        "/settings" => sub(settings::SettingsApi),
    ),
    tag = "Root",
)]
pub struct RootApi;

async fn health() -> HttpResponse {
    HttpResponse::Ok().finish()
}

// A test-only table must neither become a root nor mount production routes.
#[routes::routes(routes(
    "/hidden" => get(health),
    "/mock" => sub(items::ItemsApi),
))]
#[cfg(test)]
pub struct TestApi;
