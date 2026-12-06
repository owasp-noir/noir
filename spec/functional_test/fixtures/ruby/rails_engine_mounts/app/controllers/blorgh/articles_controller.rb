class Blorgh::ArticlesController < ApplicationController
  def index
    @articles = Article.where(tag: params[:tag])
  end

  def show; end
end
