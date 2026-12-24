class ItemsController < ApplicationController
  def show; params.fetch(:cursor); end
  def create
    params.expect(
      item: [:title, :slug]
    )
  end
end
