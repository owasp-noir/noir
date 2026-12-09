class WebhooksController < ApplicationController
  def create
    payload = JSON.parse(request.body.read)
    secret = payload["secret"]
    order_id = payload.fetch(:orderId)
  end
end
