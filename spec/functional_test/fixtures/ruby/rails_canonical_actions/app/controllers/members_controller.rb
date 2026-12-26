class MembersController < ApplicationController
  def index
    head :ok
  end

  def create
    head :created
  end

  def update
    params[:roles]
    head :ok
  end

  def destroy
    head :no_content
  end
end
