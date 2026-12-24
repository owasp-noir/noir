require "spec"
require "../../../src/miniparsers/padrino_route_extractor"

describe Noir::PadrinoRouteExtractor do
  it "composes named controller routes, explicit maps and literal routes from AST scopes" do
    source = <<-RUBY
      Demo.controllers :posts do
        get(
          :index
        ) { params[:first] }; get(:show, with: [:id]) { params[:second] }
        get :archive, map: '/special' do end
        get '/literal' do end
      end
      Demo.controllers :comments, :parent => :post do
        get :index do end
      end
      RUBY
    routes = Noir::PadrinoRouteExtractor.extract(source)
    routes.map(&.path).should eq(["/posts", "/posts/show/:id", "/special", "/posts/literal", "/post/:post_id/comments"])
    routes.map(&.app).uniq!.should eq(["Demo"])
    routes[0].body.should eq("params[:first]")
    routes[1].body.should eq("params[:second]")
  end

  it "reads wrapped mount chains and ignores quoted and commented examples" do
    source = <<-RUBY
      # Padrino.mount('fake').to('/comment')
      hint = "Padrino.mount('fake').to('/quoted')"
      ::Padrino.mount(
        'blog_app', app_class: 'Blog'
      ).to(
        '/blog/'
      )
      Padrino.mount('core', :app_class => 'CoreApp').to('/')
      RUBY
    mounts = Noir::PadrinoRouteExtractor.mounts(source)
    mounts.size.should eq(2)
    mounts.first.keys.should eq(["blog_app", "BlogApp", "Blog"])
    mounts.first.prefix.should eq("/blog")
    mounts.last.prefix.should eq("")
  end
end
