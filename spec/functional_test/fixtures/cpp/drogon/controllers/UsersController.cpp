#include <drogon/HttpController.h>
#include <drogon/HttpSimpleController.h>

using namespace drogon;

class UsersController : public drogon::HttpController<UsersController> {
public:
    METHOD_LIST_BEGIN
    ADD_METHOD_TO(UsersController::listUsers, "/api/users", Get);
    ADD_METHOD_TO(UsersController::createUser, "/api/users", Post);
    ADD_METHOD_TO(UsersController::getUser, "/api/users/{id}", Get);
    ADD_METHOD_TO(UsersController::updateUser, "/api/users/{id}", Put);
    ADD_METHOD_TO(UsersController::deleteUser, "/api/users/{id}", Delete);
    ADD_METHOD_TO(UsersController::getProfile, "/api/users/{id}/profile", Get);
    METHOD_LIST_END

    void listUsers(const HttpRequestPtr &req,
                   std::function<void(const HttpResponsePtr &)> &&callback) {
        auto search = req->getParameter("search");
        auto limit = req->getParameter("limit");
        auto resp = HttpResponse::newHttpResponse();
        callback(resp);
    }

    void createUser(const HttpRequestPtr &req,
                    std::function<void(const HttpResponsePtr &)> &&callback) {
        auto body = req->getJsonObject();
        auto resp = HttpResponse::newHttpResponse();
        callback(resp);
    }

    void getUser(const HttpRequestPtr &req,
                 std::function<void(const HttpResponsePtr &)> &&callback,
                 const std::string &id) {
        auto resp = HttpResponse::newHttpResponse();
        callback(resp);
    }

    void updateUser(const HttpRequestPtr &req,
                    std::function<void(const HttpResponsePtr &)> &&callback,
                    const std::string &id) {
        auto body = req->getJsonObject();
        auto resp = HttpResponse::newHttpResponse();
        callback(resp);
    }

    void deleteUser(const HttpRequestPtr &req,
                    std::function<void(const HttpResponsePtr &)> &&callback,
                    const std::string &id) {
        auto resp = HttpResponse::newHttpResponse();
        callback(resp);
    }

    void getProfile(const HttpRequestPtr &req,
                    std::function<void(const HttpResponsePtr &)> &&callback,
                    const std::string &id) {
        auto token = req->getHeader("X-API-Token");
        auto resp = HttpResponse::newHttpResponse();
        callback(resp);
    }
};

class StatusController : public drogon::HttpSimpleController<StatusController> {
public:
    PATH_LIST_BEGIN
    PATH_ADD("/status", Get);
    PATH_LIST_END

    void asyncHandleHttpRequest(const HttpRequestPtr &req,
                                std::function<void(const HttpResponsePtr &)> &&callback) override;
};

void StatusController::asyncHandleHttpRequest(
    const HttpRequestPtr &req,
    std::function<void(const HttpResponsePtr &)> &&callback) {
    auto view = req->getParameter("view");
    callback(HttpResponse::newHttpResponse());
}
