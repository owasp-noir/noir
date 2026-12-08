#pragma once
#include <drogon/WebSocketController.h>

using namespace drogon;

class ChatCtrl : public drogon::WebSocketController<ChatCtrl>
{
  public:
    WS_PATH_LIST_BEGIN
    WS_PATH_ADD("/chat", Get);
    WS_PATH_LIST_END

    void handleNewMessage(const WebSocketConnectionPtr &,
                          std::string &&,
                          const WebSocketMessageType &) override
    {
    }

    void handleNewConnection(const HttpRequestPtr &req,
                             const WebSocketConnectionPtr &) override
    {
        auto room = req->getParameter("room");
    }

    void handleConnectionClosed(const WebSocketConnectionPtr &) override
    {
    }

  private:
    void inspectRequest(const HttpRequestPtr &req)
    {
        auto mode = req->getHeader("X-Mode");
    }
};
