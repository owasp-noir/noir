#include "crow.h"

void register_payloads(crow::SimpleApp& app) {
    CROW_ROUTE(app, "/combine").methods("POST"_method)
    ([](const crow::request& req) {
        auto payload = crow::json::load(req.body);
        crow::json::wvalue out;
        // payload["comment"]
        out["sum"] = payload["left"].i() + payload["right"].i();
        return out;
    });
    CROW_ROUTE(app, "/opaque").methods("POST"_method)
    ([](const crow::request& req) {
        auto value = crow::json::load(req.body);
        value = crow::json::load("{}");
        return crow::response(value["unrelated"].i());
    });
}
