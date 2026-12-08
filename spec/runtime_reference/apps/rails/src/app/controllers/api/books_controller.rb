module Api
  class BooksController < ActionController::Base
    def index
      render json: []
    end

    def show
      render json: {id: params[:id]}
    end

    def update
      render json: {id: params[:id]}
    end

    def reserve
      render json: {id: params[:id]}
    end
  end
end
