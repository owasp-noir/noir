require "../../spec_helper"
require "../../../src/models/noir"
require "file_utils"

# Ruby routing shapes that real apps use and the analyzers used to miss.
# Each example scans a throwaway tree end to end, so detection, analysis
# and optimization all run as they do from the CLI.
private def scan_ruby_tree(files : Hash(String, String)) : Array(Endpoint)
  root = File.tempname("noir-ruby-route-gaps")
  files.each do |rel, body|
    path = File.join(root, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  runner = NoirRunner.new(options)
  runner.detect
  runner.analyze
  runner.endpoints
ensure
  CodeLocator.instance.reset_files
  FileUtils.rm_rf(root) if root
end

private def find_ep(endpoints : Array(Endpoint), method : String, url : String) : Endpoint
  endpoints.find { |e| e.method == method && e.url == url } ||
    fail "missing #{method} #{url} in #{endpoints.map { |e| "#{e.method} #{e.url}" }}"
end

private def param_names(endpoint : Endpoint, type : String) : Array(String)
  endpoint.params.select(&.param_type.==(type)).map(&.name).sort!
end

RAILS_GEMFILE   = %(source "https://rubygems.org"\ngem "rails"\n)
SINATRA_GEMFILE = %(source "https://rubygems.org"\ngem "sinatra"\n)
PADRINO_GEMFILE = %(source "https://rubygems.org"\ngem "padrino"\ngem "sinatra"\n)

describe "Ruby route gaps" do
  it "distinguishes real reads and quoted examples after multibyte text" do
    endpoints = scan_ruby_tree({
      "Gemfile" => SINATRA_GEMFILE,
      "app.rb"  => <<-'RUBY',
        require 'sinatra'
        get '/unicode' do
          label = "한글한글한글"; params[:live]
          label = "한"; note = "params[:false_positive]"
          label = "한글한글한글 params[:ghost]"
          label = "한글한글한글 #{params[:interpolated]}"
          label = "한글한글한글"; request.env['HTTP_X_TENANT']
        end
        RUBY
    })

    endpoint = find_ep(endpoints, "GET", "/unicode")
    param_names(endpoint, "query").should eq(["interpolated", "live"])
    param_names(endpoint, "header").should eq(["X-Tenant"])
  end

  it "does not treat accessor-shaped strings as Sinatra request params" do
    endpoints = scan_ruby_tree({
      "Gemfile" => SINATRA_GEMFILE,
      "app.rb"  => <<-'RUBY',
        require 'sinatra'
        get '/search' do
          hint = "params[:debug] params.fetch(:secret) request.env['HTTP_ROLE'] headers['X-Role'] cookies[:session]"
          quoted = %q(params[:percent_debug])
          quoted = %Q{params[:percent_debug_again]}
          label = "#{params[:filter]}"
          label = %Q{#{params[:percent_live]}}
          shell = `echo #{params[:shell]} #{params[:other]}`
          params['q']
        end
        get "#@path_prefix/items" do
        end
        RUBY
    })

    search = find_ep(endpoints, "GET", "/search")
    param_names(search, "query").should eq(["filter", "other", "percent_live", "q", "shell"])
    param_names(search, "header").should be_empty
    param_names(search, "cookie").should be_empty
    find_ep(endpoints, "GET", "/{path_prefix}/items")
  end

  it "does not let quoted framework markers hide Sinatra routes" do
    endpoints = scan_ruby_tree({
      "Gemfile" => SINATRA_GEMFILE,
      "app.rb"  => <<-RUBY,
        require 'sinatra'
        hint = "Rails.application.routes.draw"
        quoted_hint = %q{Hanami::Routes}
        get '/search' do
          params[:q]
        end
        RUBY
    })

    search = find_ep(endpoints, "GET", "/search")
    param_names(search, "query").should eq(["q"])
  end

  it "does not treat accessor-shaped strings as Padrino request params" do
    endpoints = scan_ruby_tree({
      "Gemfile"    => PADRINO_GEMFILE,
      "app/app.rb" => <<-'RUBY',
        require 'padrino-core'
        class SearchApp < Padrino::Application
          get '/search' do
            hint = "params[:debug] params.fetch(:secret) request.env['HTTP_ROLE'] headers['X-Role'] cookies[:session]"
            label = "#{params[:filter]}"
            params['q']
          end
        end
        RUBY
    })

    search = find_ep(endpoints, "GET", "/search")
    param_names(search, "query").should eq(["filter", "q"])
    param_names(search, "header").should be_empty
    param_names(search, "cookie").should be_empty
  end

  it "does not treat accessor-shaped strings as Rails request params" do
    endpoints = scan_ruby_tree({
      "Gemfile"                              => RAILS_GEMFILE,
      "config/routes.rb"                     => "Rails.application.routes.draw do\n  get '/search', to: 'search#index'\nend\n",
      "app/controllers/search_controller.rb" => <<-'RUBY',
        class SearchController < ApplicationController
          def index
            hint = "params[:debug] params.fetch(:secret) request.headers['X-Role'] request.env['HTTP_ROLE'] cookies[:session]"
            label = "#{params[:filter]}"
            params['q']
          end
        end
        RUBY
    })

    search = find_ep(endpoints, "GET", "/search")
    param_names(search, "query").should eq(["filter", "q"])
    param_names(search, "header").should be_empty
    param_names(search, "cookie").should be_empty
  end

  it "reads Rails 8 params.expect as strong params" do
    endpoints = scan_ruby_tree({
      "Gemfile"                                => RAILS_GEMFILE,
      "config/routes.rb"                       => "Rails.application.routes.draw do\n  resources :products\nend\n",
      "app/controllers/products_controller.rb" => <<-RUBY,
        class ProductsController < ApplicationController
          def create
            @product = Product.new(product_params)
          end

          def update
            @product.update(params.expect(product: [[ :sku ]]))
          end

          private
            def product_params
              params.expect(product: [ :name, :price, tags: [] ])
            end
        end
        RUBY
    })

    param_names(find_ep(endpoints, "POST", "/products"), "form").should eq(%w[name price tags])
    param_names(find_ep(endpoints, "PATCH", "/products/:id"), "form").should eq(%w[sku])
  end

  it "keeps Action Cable mounts scoped to their Rails app in a monorepo" do
    endpoints = scan_ruby_tree({
      "Gemfile"                   => RAILS_GEMFILE,
      "apps/one/config/routes.rb" => <<-RUBY,
        Rails.application.routes.draw do
          mount ActionCable.server => "/one-cable"
        end
        RUBY
      "apps/one/app/channels/one_channel.rb" => <<-RUBY,
        class OneChannel < ApplicationCable::Channel
          def ping
          end
        end
        RUBY
      "apps/two/config/routes.rb" => <<-RUBY,
        Rails.application.routes.draw do
          mount ActionCable.server => "/two-cable"
        end
        RUBY
      "apps/two/app/channels/two_channel.rb" => <<-RUBY,
        class TwoChannel < ApplicationCable::Channel
          def pong
          end
        end
        RUBY
    })

    endpoints.select(&.url.starts_with?("ws://")).map(&.url).sort!.should eq([
      "ws://one-cable/OneChannel/ping",
      "ws://two-cable/TwoChannel/pong",
    ])
  end

  it "finds Action Cable channels that inherit from an absolute base constant" do
    endpoints = scan_ruby_tree({
      "Gemfile"                      => RAILS_GEMFILE,
      "app/channels/live_channel.rb" => <<-RUBY,
        class LiveChannel < ::ApplicationCable::Channel
          def ping
          end
        end
        RUBY
      "app/channels/alerts_channel.rb" => <<-RUBY,
        class AlertsChannel < ::ActionCable::Channel::Base
          def publish
          end
        end
        RUBY
    })

    endpoints.select(&.url.starts_with?("ws://")).map(&.url).sort!.should eq([
      "ws://cable/AlertsChannel/publish",
      "ws://cable/LiveChannel/ping",
    ])
  end

  it "omits Action Cable actions made private by a visibility list" do
    endpoints = scan_ruby_tree({
      "Gemfile"                       => RAILS_GEMFILE,
      "app/channels/admin_channel.rb" => <<-RUBY,
        class AdminChannel < ApplicationCable::Channel
          def internal_status
          end

          def refresh
          end

          private :internal_status
        end
        RUBY
    })

    endpoints.select(&.url.starts_with?("ws://")).map(&.url).should eq(["ws://cable/AdminChannel/refresh"])
  end

  it "ignores Action Cable class examples inside percent strings" do
    endpoints = scan_ruby_tree({
      "Gemfile"                       => RAILS_GEMFILE,
      "app/channels/documentation.rb" => <<-RUBY,
        documentation = %q{
          class GhostChannel < ApplicationCable::Channel
            def expose
            end
          end
        }
        RUBY
    })

    endpoints.select(&.url.starts_with?("ws://")).should be_empty
  end

  it "keeps real Action Cable actions after a quoted private example" do
    endpoints = scan_ruby_tree({
      "Gemfile"                      => RAILS_GEMFILE,
      "app/channels/live_channel.rb" => <<-RUBY,
        class LiveChannel < ApplicationCable::Channel
          documentation = %q{
            private
            def hidden
            end
          }

          def refresh
          end
        end
        RUBY
    })

    endpoints.select(&.url.starts_with?("ws://")).map(&.url).should eq(["ws://cable/LiveChannel/refresh"])
  end

  it "does not index WEBrick servlet examples inside percent strings" do
    endpoints = scan_ruby_tree({
      "app.rb" => <<-RUBY,
        server = WEBrick::HTTPServer.new
        documentation = %q{
          class GhostServlet < WEBrick::HTTPServlet::AbstractServlet
            def do_GET(req, res)
            end
          end
        }
        server.mount "/ghost", GhostServlet
        RUBY
    })

    endpoints.should be_empty
  end

  it "does not treat a quoted Grape marker as proof that a file declares Grape routes" do
    endpoints = scan_ruby_tree({
      "Gemfile" => %(source "https://rubygems.org"\ngem "grape"\n),
      "api.rb"  => <<-RUBY,
        class API < Grape::API
          get "/real" do
          end
        end
        RUBY
      "helper.rb" => <<-RUBY,
        marker = "Grape::API"
        get "/not-a-route" do
        end
        RUBY
    })

    find_ep(endpoints, "GET", "/real")
    endpoints.map(&.url).should_not contain("/not-a-route")
  end

  it "joins Hanami route calls opened with a parenthesis onto the next line" do
    endpoints = scan_ruby_tree({
      "Gemfile"          => %(source "https://rubygems.org"\ngem "hanami"\n),
      "config/routes.rb" => <<-RUBY,
        module Shop
          class Routes < Hanami::Routes
            get(
              "/orders/:order_id",
              to: "orders.show",
            )
          end
        end
        RUBY
    })

    find_ep(endpoints, "GET", "/orders/:order_id")
  end

  it "does not enter a Roda route block from a string literal" do
    endpoints = scan_ruby_tree({
      "Gemfile" => %(source "https://rubygems.org"\ngem "roda"\n),
      "app.rb"  => <<-RUBY,
        hint = "Roda route do"
        r.get "/not-a-route" do
        end
        RUBY
    })

    endpoints.should be_empty
  end

  it "does not treat quoted Roda route calls as endpoints" do
    endpoints = scan_ruby_tree({
      "Gemfile" => %(source "https://rubygems.org"\ngem "roda"\n),
      "app.rb"  => <<-RUBY,
        require 'roda'
        route do |r|
          hint = "r.get '/quoted' do"
          r.get '/real' do
          end
        end
        RUBY
    })

    find_ep(endpoints, "GET", "/real")
    endpoints.map(&.url).should_not contain("/quoted")
  end

  it "recognizes Sinatra routes declared with named regexp captures" do
    endpoints = scan_ruby_tree({
      "Gemfile" => SINATRA_GEMFILE,
      "app.rb"  => <<-RUBY,
        require 'sinatra'
        route :get, %r{/posts/(?<slug>[^/]+)} do
        end
        RUBY
    })

    find_ep(endpoints, "GET", "/posts/:slug")
  end

  it "replaces simple unnamed regexp captures with path placeholders" do
    endpoints = scan_ruby_tree({
      "Gemfile" => SINATRA_GEMFILE,
      "app.rb"  => <<-RUBY,
        require 'sinatra'
        route :get, %r{/legacy/([0-9]+)} do
        end
        RUBY
    })

    find_ep(endpoints, "GET", "/legacy/:param1")
  end

  it "merges a Rails action's helper params in the order the helpers are defined" do
    endpoints = scan_ruby_tree({
      "Gemfile"                               => RAILS_GEMFILE,
      "config/routes.rb"                      => "Rails.application.routes.draw do\n  get '/reports', to: 'reports#index'\nend\n",
      "app/controllers/reports_controller.rb" => <<-RUBY,
        class ReportsController < ApplicationController
          def alpha_filter
            params[:alpha]
          end

          def beta_filter
            params[:beta]
          end

          def index
            beta_filter
            alpha_filter
            params[:page]
          end
        end
        RUBY
    })

    report = find_ep(endpoints, "GET", "/reports")
    report.params.select(&.param_type.==("query")).map(&.name).should eq(%w[page alpha beta])
  end

  it "resolves Rails controllers from every app/controllers root the app autoloads" do
    endpoints = scan_ruby_tree({
      "Gemfile"          => RAILS_GEMFILE,
      "config/routes.rb" => <<-RUBY,
        Rails.application.routes.draw do
          namespace :api do
            resources :assistants, only: [:show] do
              member do
                get :metrics
              end
            end
          end
          get 'challenge/:id', to: 'domains#verify'
        end
        RUBY
      "app/controllers/application_controller.rb"               => "class ApplicationController < ActionController::Base\nend\n",
      "extra/app/controllers/api/assistants_controller.rb"      => "class Api::AssistantsController < ApplicationController\n  def show; end\n\n  def metrics\n    params[:range]\n  end\nend\n",
      "extra/app/controllers/domains_controller.rb"             => "class DomainsController < ApplicationController\n  def verify\n  end\nend\n",
      "nested_app/config/routes.rb"                             => "Rails.application.routes.draw do\nend\n",
      "nested_app/app/controllers/api/assistants_controller.rb" => "class Api::AssistantsController < ActionController::Base\n  def show; end\nend\n",
    })

    metrics = find_ep(endpoints, "GET", "/api/assistants/:id/metrics")
    metrics.handler.try(&.path).to_s.should end_with("extra/app/controllers/api/assistants_controller.rb")
    metrics.handler.try(&.line).should eq(4)
    param_names(metrics, "query").should eq(%w[range])
    find_ep(endpoints, "GET", "/api/assistants/:id").handler.try(&.path).to_s.should end_with("extra/app/controllers/api/assistants_controller.rb")
    find_ep(endpoints, "GET", "/challenge/:id").handler.try(&.path).to_s.should end_with("extra/app/controllers/domains_controller.rb")
  end

  it "keeps callback path evidence when the action reads the same key and skips unreachable fallbacks" do
    endpoints = scan_ruby_tree({
      "Gemfile"          => RAILS_GEMFILE,
      "config/routes.rb" => <<-RUBY,
        Rails.application.routes.draw do
          get 'sites/:id', to: 'sites#show'
          get 'manage', to: 'sites#edit'
          get 'reports/:site_id', to: 'reports#show'
        end
        RUBY
      "app/controllers/sites_controller.rb" => <<-RUBY,
        class SitesController < ApplicationController
          before_action :set_site

          def show
            render_site(params[:id])
          end

          def edit; end

          private

          def set_site
            @site = Site.find(params[:id] || params[:site_id] || current_site)
            @label = params[:id] || params[:label]
            log(params[:label])
          end
        end
        RUBY
    })

    show = find_ep(endpoints, "GET", "/sites/:id")
    param_names(show, "path").should eq(%w[id])
    param_names(show, "query").should eq(%w[label])
    param_names(find_ep(endpoints, "GET", "/manage"), "query").should eq(%w[label site_id])
    endpoints.each { |endpoint| endpoint.params.each(&.tags.should(be_empty)) }
  end

  it "limits short-circuited callback reads to the named action while retaining independent reads" do
    endpoints = scan_ruby_tree({
      "Gemfile"          => RAILS_GEMFILE,
      "config/routes.rb" => <<-RUBY,
        Rails.application.routes.draw do
          get 'posts', to: 'posts#index'
          get 'search', to: 'posts#search'
        end
        RUBY
      "app/controllers/posts_controller.rb" => <<-RUBY,
        class PostsController < ApplicationController
          before_action :paginate

          def index; end
          def search; end

          def paginate
            if action_name == 'index' && params[:author].present? && params[:state] == 'all' && params[:limit].blank?
              return
            end
            log(params[:limit])
            action_name == selected_action && log(params[:fallback])
          end
        end
        RUBY
    })

    param_names(find_ep(endpoints, "GET", "/posts"), "query").should eq(%w[author fallback limit state])
    param_names(find_ep(endpoints, "GET", "/search"), "query").should eq(%w[fallback limit])
  end

  it "uses the routed controller's JSON format for callback params from a concern" do
    endpoints = scan_ruby_tree({
      "Gemfile"          => RAILS_GEMFILE,
      "config/routes.rb" => <<-RUBY,
        Rails.application.routes.draw do
          post 'messages', to: 'messages#create'
          get 'teams/:team_id', to: 'teams#show'
        end
        RUBY
      "app/controllers/concerns/assignment.rb" => <<-RUBY,
        module Assignment
          def check_team
            Team.find(params[:team_id])
          end
        end
        RUBY
      "app/controllers/messages_controller.rb" => <<-RUBY,
        class MessagesController < ApplicationController
          include Assignment
          before_action :check_team

          def create
            render json: Message.create!(text: params[:text])
          end
        end
        RUBY
    })

    create = find_ep(endpoints, "POST", "/messages")
    param_names(create, "json").should eq(%w[team_id text])
    param_names(create, "form").should be_empty
  end

  it "attributes Rails params to the methods an action really calls, and callback reads to the routes they serve" do
    endpoints = scan_ruby_tree({
      "Gemfile"          => RAILS_GEMFILE,
      "config/routes.rb" => <<-RUBY,
        Rails.application.routes.draw do
          resource :profile, only: [:update] do
            member do
              put :set_active_account
            end
          end
          resources :contacts, only: [:create] do
            resources :notes, only: [:create, :show]
          end
          get 'pages', to: 'pages#index'
          get 'themes/:theme', to: 'themes#show'
        end
        RUBY
      "app/controllers/profiles_controller.rb" => <<-RUBY,
        class ProfilesController < ApplicationController
          def update
            @user.update!(profile_params)
          end

          def set_active_account
            find_account(profile_params[:account_id])
            allowed?(params[:controller], params[:action])
          end

          private

          def profile_params
            params.require(:profile).permit(:email, :name, :account_id)
          end
        end
        RUBY
      "app/controllers/contacts_controller.rb" => <<-RUBY,
        class ContactsController < ApplicationController
          before_action :set_contact
          before_action :set_theme

          def create
            @contact = Contact.create!(params.permit(:email))
          end

          private

          def set_contact
            return if params[:contact_id].blank?

            @contact = Contact.find(params[:contact_id])
          end

          def set_theme
            @theme = params[:theme]
          end
        end
        RUBY
      "app/controllers/notes_controller.rb" => <<-RUBY,
        class NotesController < ContactsController
          before_action :note, except: [:create]

          def create
            @note = @contact.notes.create!(note_params)
          end

          def show; end

          private

          def note
            @note ||= @contact.notes.find(params[:id])
          end

          def note_params
            params.require(:note).permit(:content)
          end
        end
        RUBY
      "app/controllers/pages_controller.rb" => <<-RUBY,
        class PagesController < ApplicationController
          def index
            render_page(params[:slug])
          end

          private

          def render_page(slug)
            locale_for(slug)
          end

          def locale_for(slug)
            params[:locale]
          end
        end
        RUBY
    })

    param_names(find_ep(endpoints, "PATCH", "/profile"), "form").should eq(%w[account_id email name])
    param_names(find_ep(endpoints, "PUT", "/profile/set_active_account"), "form").should eq(%w[account_id])
    # `set_contact` reads the nested routes' `:contact_id`, not a field.
    param_names(find_ep(endpoints, "POST", "/contacts"), "form").should eq(%w[email theme])
    note = find_ep(endpoints, "POST", "/contacts/:contact_id/notes")
    param_names(note, "form").should eq(%w[content theme])
    param_names(note, "path").should eq(%w[contact_id])
    param_names(find_ep(endpoints, "GET", "/contacts/:contact_id/notes/:id"), "path").should eq(%w[contact_id id])
    param_names(find_ep(endpoints, "GET", "/pages"), "query").should eq(%w[locale slug])
    endpoints.each { |endpoint| endpoint.params.each(&.tags.should(be_empty)) }
  end

  it "gives shallow-nested Rails resources unnested member routes" do
    controller = "class CommentsController < ApplicationController\n  def index; end\n  def create; end\n  def show; end\n  def destroy; end\nend\n"
    endpoints = scan_ruby_tree({
      "Gemfile"          => RAILS_GEMFILE,
      "config/routes.rb" => <<-RUBY,
        Rails.application.routes.draw do
          resources :posts, shallow: true do
            resources :comments do
              member do
                post :approve
              end
            end
          end
          namespace :admin do
            shallow do
              resources :posts do
                resources :comments
              end
            end
          end
        end
        RUBY
      "app/controllers/comments_controller.rb"       => controller,
      "app/controllers/admin/comments_controller.rb" => controller,
    })
    urls = endpoints.map { |e| "#{e.method} #{e.url}" }

    urls.should contain("GET /posts/:post_id/comments")
    urls.should contain("POST /posts/:post_id/comments")
    urls.should contain("GET /comments/:id")
    urls.should contain("DELETE /comments/:id")
    urls.should contain("POST /comments/:id/approve")
    urls.should contain("GET /admin/posts/:post_id/comments")
    urls.should contain("GET /admin/comments/:id")
    urls.should_not contain("GET /posts/:post_id/comments/:id")
    urls.should_not contain("GET /admin/posts/:post_id/comments/:id")
  end

  it "names Rails resource keys the way Rails routes them" do
    controller = "class StatusesController < ApplicationController\n  def show; end\nend\n"
    endpoints = scan_ruby_tree({
      "Gemfile"          => RAILS_GEMFILE,
      "config/routes.rb" => <<-RUBY,
        Rails.application.routes.draw do
          resources :statuses, only: [:show] do
            resource :context, only: [:show]
            get :history
            member do
              post :pin
            end
            collection do
              get :recent
            end
          end
          resources :articles, param: :slug, only: [] do
            resources :comments, only: [:show]
          end
          resources :photos, as: :images, only: [] do
            get :preview
          end
        end
        RUBY
      "app/controllers/statuses_controller.rb" => controller,
      "app/controllers/contexts_controller.rb" => "class ContextsController < ApplicationController\n  def show; end\nend\n",
      "app/controllers/comments_controller.rb" => "class CommentsController < ApplicationController\n  def show; end\nend\n",
    })
    urls = endpoints.map { |e| "#{e.method} #{e.url}" }

    urls.should contain("GET /statuses/:id")
    urls.should contain("GET /statuses/:status_id/context")
    urls.should contain("GET /statuses/:status_id/history")
    urls.should contain("POST /statuses/:id/pin")
    urls.should contain("GET /statuses/recent")
    urls.should contain("GET /articles/:article_slug/comments/:id")
    urls.should contain("GET /photos/:image_id/preview")
    param_names(find_ep(endpoints, "GET", "/articles/:article_slug/comments/:id"), "path").should eq(%w[article_slug id])
  end

  it "routes symbol verbs inside a Rails controller block to that controller" do
    endpoints = scan_ruby_tree({
      "Gemfile"          => RAILS_GEMFILE,
      "config/routes.rb" => <<-RUBY,
        Rails.application.routes.draw do
          controller :static do
            get :privacy
            get :terms
          end
          scope controller: :pages do
            get :about
          end
        end
        RUBY
      "app/controllers/pages_controller.rb" => "class PagesController < ApplicationController\n  def about\n    params[:lang]\n  end\nend\n",
    })

    find_ep(endpoints, "GET", "/privacy")
    find_ep(endpoints, "GET", "/terms")
    param_names(find_ep(endpoints, "GET", "/about"), "query").should eq(%w[lang])
  end

  it "keeps Grape mount paths and types declared GET params as query" do
    endpoints = scan_ruby_tree({
      "Gemfile"         => %(source "https://rubygems.org"\ngem "grape"\n),
      "app/api/root.rb" => <<-RUBY,
        module API
          class Root < Grape::API
            prefix :api
            mount API::Users
            mount API::Social => "/social"
          end
        end
        RUBY
      "app/api/users.rb" => <<-RUBY,
        module API
          class Users < Grape::API
            resource :users do
              params do
                optional :page, type: Integer
              end
              get do
              end
              params do
                requires :name, type: String
              end
              post do
              end
            end
          end
        end
        RUBY
      "app/api/social.rb" => <<-RUBY,
        module API
          class Social < Grape::API
            get :feed do
            end
          end
        end
        RUBY
    })

    find_ep(endpoints, "GET", "/social/api/feed")
    param_names(find_ep(endpoints, "GET", "/api/users"), "query").should eq(%w[page])
    param_names(find_ep(endpoints, "POST", "/api/users"), "json").should eq(%w[name])
  end

  it "reads GitLab's Grape shapes: option-only verbs, continued namespaces, loops and concerns (#3317)" do
    endpoints = scan_ruby_tree({
      "Gemfile"        => %(source "https://rubygems.org"\ngem "grape"\n),
      "app/api/api.rb" => <<-RUBY,
        class API < Grape::API
          prefix :api
          version 'v4', using: :path
          mount Things
          mount Pkgs
        end
        RUBY
      "app/api/things.rb" => <<-'RUBY',
        class Things < Grape::API
          resource :things do
            namespace ':id/files' do
              get urgency: :low do
                present []
              end
              delete urgency: :low do
                status 204
              end
            end
            namespace 'conans/:package_name',
              requirements: { package_name: /.+/ } do
              get 'search' do
                present []
              end
            end
          end
          { "group" => :groups, "project" => :projects }.each do |source_type, category|
            resource source_type.pluralize, requirements: {} do
              get ":id/members" do
              end
            end
          end
          [:issues, :snippets].each do |kind|
            get ":id/#{kind}/notes" do
            end
          end
          [Issue, Snippet].each do |model|
            resource model.name.underscore do
              get ":id/#{models_path}/discussions" do
              end
            end
          end
        end
        RUBY
      # A same-named Rails concern with no routes must not capture the include.
      "app/models/concerns/shared.rb" => <<-RUBY,
        module Shared
          extend ActiveSupport::Concern
          included do
            has_many :things
          end
        end
        RUBY
      "app/api/concerns/shared.rb" => <<-RUBY,
        module API
          module Concerns
            module Shared
              extend ActiveSupport::Concern
              included do
                namespace 'users' do
                  params do
                    optional :ignorecase, type: Boolean
                  end
                  get 'authenticate' do
                  end
                end
              end
            end
          end
        end
        RUBY
      "app/api/pkgs.rb" => <<-RUBY,
        class Pkgs < Grape::API
          before { authenticate! }

          namespace 'pkgs/:id',
            # the id may contain dots
            requirements: { id: /.+/ } do
            include Concerns::Shared
          end
        end
        RUBY
    })

    find_ep(endpoints, "GET", "/api/v4/things/{id}/files")
    find_ep(endpoints, "DELETE", "/api/v4/things/{id}/files")
    find_ep(endpoints, "GET", "/api/v4/things/conans/{package_name}/search")
    find_ep(endpoints, "GET", "/api/v4/groups/{id}/members")
    find_ep(endpoints, "GET", "/api/v4/projects/{id}/members")
    find_ep(endpoints, "GET", "/api/v4/{id}/issues/notes")
    find_ep(endpoints, "GET", "/api/v4/{id}/snippets/notes")
    find_ep(endpoints, "GET", "/api/v4/{model}/{id}/{models_path}/discussions")
    users = find_ep(endpoints, "GET", "/api/v4/pkgs/{id}/users/authenticate")
    users.details.code_paths.map { |info| File.basename(info.path) }.should eq(["shared.rb", "pkgs.rb"])
    users.details.code_paths.first.path.should end_with("api/concerns/shared.rb")
    endpoints.any?(&.url.includes?("\#{")).should be_false
    endpoints.none? { |e| e.url == "/users/authenticate" }.should be_true
  end

  it "prefixes modular Sinatra apps with their config.ru mapping" do
    endpoints = scan_ruby_tree({
      "Gemfile"   => %(source "https://rubygems.org"\ngem "sinatra"\n),
      "config.ru" => <<-RUBY,
        require_relative "app/api"
        map "/api/v1" do
          run Api::App
        end
        run Rack::URLMap.new("/admin" => Admin, "/" => Web)
        RUBY
      "app/api.rb"   => "require 'sinatra/base'\nmodule Api\n  class App < Sinatra::Base\n    get '/items' do\n    end\n  end\nend\n",
      "app/admin.rb" => "require 'sinatra/base'\nclass Admin < Sinatra::Base\n  get '/stats' do\n  end\nend\n",
      "app/web.rb"   => "require 'sinatra/base'\nclass Web < Sinatra::Base\n  get '/hello' do\n  end\nend\n",
    })

    find_ep(endpoints, "GET", "/api/v1/items")
    find_ep(endpoints, "GET", "/admin/stats")
    find_ep(endpoints, "GET", "/hello")
  end

  it "reads only HTTP_* Rack env keys as headers, by their header name" do
    route = <<-RUBY
      get '/whoami' do
        auth = request.env["omniauth.auth"]
        ip = request.env["REMOTE_ADDR"]
        ua = request.env["HTTP_USER_AGENT"]
      end
      RUBY
    sinatra = scan_ruby_tree({
      "Gemfile" => %(source "https://rubygems.org"\ngem "sinatra"\n),
      "app.rb"  => "require 'sinatra'\n#{route}",
    })
    padrino = scan_ruby_tree({
      "Gemfile"    => %(source "https://rubygems.org"\ngem "padrino"\n),
      "app/app.rb" => "class Demo < Padrino::Application\n#{route}\nend\n",
    })

    {sinatra, padrino}.each do |endpoints|
      param_names(find_ep(endpoints, "GET", "/whoami"), "header").should eq(%w[User-Agent])
    end
  end

  it "types Hanami params once and keeps slice routes to their own actions" do
    endpoints = scan_ruby_tree({
      "Gemfile"          => %(gem "hanami", "~> 2.1"\n),
      "config/routes.rb" => <<-RUBY,
        module Bookshelf
          class Routes < Hanami::Routes
            get "/books", to: "books.index"
            post "/books", to: "books.create"
            slice :admin, at: "/admin" do
              get "/books", to: "books.index"
            end
          end
        end
        RUBY
      "app/actions/books/index.rb" => <<-RUBY,
        class Index < Bookshelf::Action
          params do
            optional(:page).value(:integer)
          end
          def handle(request, response)
            request.params[:page]
          end
        end
        RUBY
      "app/actions/books/create.rb" => <<-RUBY,
        class Create < Bookshelf::Action
          params do
            required(:title).filled(:string)
          end
          def handle(request, response)
            request.params[:title]
          end
        end
        RUBY
      "slices/admin/actions/books/index.rb" => "class Index < Admin::Action\n  def handle(request, response)\n    request.params[:q]\n  end\nend\n",
    })

    find_ep(endpoints, "GET", "/books").params.map { |p| "#{p.name}:#{p.param_type}" }.should eq(%w[page:query])
    find_ep(endpoints, "POST", "/books").params.map { |p| "#{p.name}:#{p.param_type}" }.should eq(%w[title:json])
    find_ep(endpoints, "GET", "/admin/books").params.map { |p| "#{p.name}:#{p.param_type}" }.should eq(%w[q:query])
  end

  it "models Devise skip:/only:, :omniauthable, devise_scope, and config.sign_out_via" do
    endpoints = scan_ruby_tree({
      "Gemfile"                       => RAILS_GEMFILE,
      "config/initializers/devise.rb" => "Devise.setup do |config|\n  config.sign_out_via = [:get, :delete]\nend\n",
      "app/models/user.rb"            => "class User < ApplicationRecord\n  devise :database_authenticatable, :registerable, :omniauthable\nend\n",
      "config/routes.rb"              => "Rails.application.routes.draw do\n  devise_for :users, skip: [:registrations]\n  devise_scope :user do get 'login', to: 'devise/sessions#new' end\nend\n",
    })
    urls = endpoints.map { |e| "#{e.method} #{e.url}" }

    urls.should contain("GET /users/sign_in")
    urls.should contain("POST /users/sign_in")
    urls.should contain("GET /users/sign_out")
    urls.should contain("DELETE /users/sign_out")
    urls.should contain("GET /users/auth/:provider")
    urls.should contain("POST /users/auth/:provider")
    urls.should contain("GET /users/auth/:provider/callback")
    urls.should contain("POST /users/auth/:provider/callback")
    urls.should contain("GET /login")
    urls.should_not contain("GET /users/sign_up")
    urls.should_not contain("POST /users")
    find_ep(endpoints, "POST", "/users/sign_in").params.map { |p| "#{p.name}:#{p.param_type}" }.should eq(%w[email:form password:form])
  end

  it "keeps the provider capture when a Devise provider list is only partly literal" do
    endpoints = scan_ruby_tree({
      "Gemfile"            => RAILS_GEMFILE,
      "app/models/user.rb" => "class User\n  devise :omniauthable, omniauth_providers: [:github, configured_provider]\nend\n",
      "config/routes.rb"   => "Rails.application.routes.draw do\n  devise_for :users\nend\n",
    })
    endpoints.select(&.url.includes?("/auth/")).map(&.url).uniq!.sort!.should eq([
      "/users/auth/:provider", "/users/auth/:provider/callback",
    ])
  end

  it "reads every Devise declaration and resolves controllers from the enclosing module scope" do
    endpoints = scan_ruby_tree({
      "Gemfile"            => RAILS_GEMFILE,
      "app/models/user.rb" => <<-RUBY,
        class User < ApplicationRecord
          include User::Omniauthable
          devise :two_factor_authenticatable,
                 otp_secret_length: 32
          devise :registerable, :recoverable,
                 :confirmable
        end
        RUBY
      "app/models/concerns/user/omniauthable.rb"    => "module User::Omniauthable\n  included do\n    devise :omniauthable\n  end\nend\n",
      "app/controllers/auth/sessions_controller.rb" => <<-RUBY,
        class Auth::SessionsController < Devise::SessionsController
          def create
            super
          end
        end
        RUBY
      "app/controllers/auth/omniauth_callbacks_controller.rb" => "class Auth::OmniauthCallbacksController < Devise::OmniauthCallbacksController\nend\n",
      "config/routes.rb"                                      => "Rails.application.routes.draw do\n  scope module: :auth do\n    devise_for :users, path: 'auth', format: false\n  end\nend\n",
    })
    urls = endpoints.map { |e| "#{e.method} #{e.url}" }

    ["GET /auth/sign_in", "POST /auth/sign_in", "DELETE /auth/sign_out", "GET /auth/sign_up", "POST /auth",
     "PUT /auth", "PATCH /auth", "GET /auth/password/new", "PUT /auth/password", "GET /auth/confirmation",
     "POST /auth/auth/:provider/callback"].each { |route| urls.should contain(route) }
    urls.should_not contain("GET /auth/unlock/new")
    urls.should_not contain("GET /users/sign_in")

    find_ep(endpoints, "POST", "/auth/sign_in").handler.try { |h| {h.name, h.path.try { |p| File.basename(p) }, h.line} }
      .should eq({"sessions#create", "sessions_controller.rb", 2})
    find_ep(endpoints, "GET", "/auth/sign_in").handler.should eq(Handler.new("devise/sessions#new"))
    # Auth::RegistrationsController is routed but not in the scan.
    find_ep(endpoints, "POST", "/auth").handler.should be_nil
    find_ep(endpoints, "GET", "/auth/auth/:provider/callback").handler.try(&.name).should eq("omniauth_callbacks#:provider")
  end

  it "uses a subclass's redefined Devise param reader instead of Devise's built-in defaults" do
    endpoints = scan_ruby_tree({
      "Gemfile"                                   => RAILS_GEMFILE,
      "app/controllers/application_controller.rb" => "class ApplicationController < ActionController::API\nend\n",
      "app/controllers/sessions_controller.rb"    => <<-RUBY,
        class SessionsController < Devise::SessionsController
          private
          def sign_in_params
            params.require(:user).permit(:username, :otp)
          end
        end
        RUBY
      "config/routes.rb" => "Rails.application.routes.draw do\n  devise_for :users, controllers: { sessions: :sessions }\nend\n",
    })

    find_ep(endpoints, "POST", "/users/sign_in").params.map { |p| "#{p.name}:#{p.param_type}" }.should eq(%w[username:json otp:json])
    find_ep(endpoints, "POST", "/users").params.map { |p| "#{p.name}:#{p.param_type}" }.should eq(%w[email:json password:json password_confirmation:json])
    find_ep(endpoints, "PATCH", "/users").params.map { |p| "#{p.name}:#{p.param_type}" }.should eq(%w[email:json password:json password_confirmation:json current_password:json])
    find_ep(endpoints, "POST", "/users/password").params.map { |p| "#{p.name}:#{p.param_type}" }.should eq(%w[email:json])
    find_ep(endpoints, "PUT", "/users/password").params.map { |p| "#{p.name}:#{p.param_type}" }.should eq(%w[reset_password_token:json password:json password_confirmation:json])
    find_ep(endpoints, "POST", "/users/confirmation").params.map { |p| "#{p.name}:#{p.param_type}" }.should eq(%w[email:json])
    find_ep(endpoints, "POST", "/users/unlock").params.map { |p| "#{p.name}:#{p.param_type}" }.should eq(%w[email:json])
  end

  it "joins a hash-rocket route whose controller#action sits on the next line, and maps a dashed member path to its underscored action" do
    endpoints = scan_ruby_tree({
      "Gemfile"                                   => RAILS_GEMFILE,
      "app/controllers/application_controller.rb" => "class ApplicationController < ActionController::API\nend\n",
      "app/controllers/users_controller.rb"       => <<-RUBY,
        class UsersController < ApplicationController
          def reset_bounce_score; end
          def update_section; end
        end
        RUBY
      "config/routes.rb" => <<-RUBY,
        Rails.application.routes.draw do
          resources :users, only: [] do
            member do
              post "reset-bounce-score"
            end
          end
          put "dash/:id/section" =>
                "users#update_section",
              :constraints => { id: /d+/ }
        end
        RUBY
    })

    find_ep(endpoints, "POST", "/users/:id/reset-bounce-score").handler.try(&.name).should eq("users#reset_bounce_score")
    find_ep(endpoints, "PUT", "/dash/:id/section").handler.try(&.name).should eq("users#update_section")
  end

  it "unrolls an each loop over a list the app defines as a literal, in block and brace form" do
    endpoints = scan_ruby_tree({
      "Gemfile"                                   => RAILS_GEMFILE,
      "app/controllers/application_controller.rb" => "class ApplicationController < ActionController::API\nend\n",
      "app/controllers/list_controller.rb"        => "class ListController < ApplicationController\n  def latest; end\n  def top; end\nend\n",
      "lib/discourse.rb"                          => <<-RUBY,
        module Discourse
          def self.filters
            @filters ||= %i[latest top]
          end

          def self.computed
            @computed ||= filters.map(&:to_s)
          end
        end
        RUBY
      "config/routes.rb" => <<-'RUBY',
        Rails.application.routes.draw do
          Discourse.filters.each { |filter| get "#{filter}" => "list##{filter}" }
          scope "/c" do
            Discourse.filters.each do |filter|
              get "/l/#{filter}" => "list##{filter}"
            end
          end
          Discourse.computed.each { |kind| get "k/#{kind}" => "list#latest" }
        end
        RUBY
    })

    find_ep(endpoints, "GET", "/latest").handler.try(&.name).should eq("list#latest")
    find_ep(endpoints, "GET", "/top").handler.try(&.name).should eq("list#top")
    find_ep(endpoints, "GET", "/c/l/top")
    # A computed list stays unresolved: the route is kept with its placeholder.
    endpoints.map(&.url).should contain("/k/{kind}")
    endpoints.none?(&.url.includes?("filter")).should be_true
  end

  it "unrolls only the list the named constant defines, and adds what plugins push onto it" do
    routes = <<-'RUBY'
      Rails.application.routes.draw do
        Discourse.filters.each { |f| get "g/#{f}" => "list#show" }
        Admin::Discourse.filters.each { |f| get "adm/#{f}" => "list#show" }
      end
      RUBY
    base = {
      "Gemfile"                                   => RAILS_GEMFILE,
      "app/controllers/application_controller.rb" => "class ApplicationController < ActionController::API\nend\n",
      "app/controllers/list_controller.rb"        => "class ListController < ApplicationController\n  def show; end\nend\n",
      "lib/discourse.rb"                          => "module Discourse\n  def self.filters\n    @filters ||= %i[latest top]\n  end\nend\n",
      # Another constant's method of the same name, and a lookalike class.
      "app/services/legacy/discourse.rb" => "class FakeDiscourse\n  def self.filters\n    %i[fake]\n  end\nend\n",
      "config/routes.rb"                 => routes,
    }
    endpoints = scan_ruby_tree(base.merge({"plugins/voting/plugin.rb" => "Discourse.filters.push(:votes)\n"}))
    urls = endpoints.map(&.url)
    urls.should contain("/g/latest")
    urls.should contain("/g/top")
    urls.should contain("/g/votes")
    urls.should_not contain("/g/fake")
    # `Admin::Discourse` is `admin/discourse.rb`; no such file is in the scan.
    urls.should_not contain("/adm/latest")
    urls.should_not contain("/g/{f}")

    # A value only runtime knows: the unrolled copies are a floor and the
    # placeholder route stays.
    open_ended = scan_ruby_tree(base.merge({"plugins/x/plugin.rb" => "Discourse.filters.concat(Registry.names)\n"})).map(&.url)
    open_ended.should contain("/g/latest")
    open_ended.should contain("/g/{f}")
  end

  it "resolves permit lists named by a method or an unknown constant in time linear in the controller" do
    app = ->(n : Int32) do
      actions = (0...n).join { |i| "  def a#{i}\n    Thing.create(params.require(:thing).permit(#{i.even? ? "allowed" : "SHARED"}))\n  end\n" }
      {
        "Gemfile"                                   => RAILS_GEMFILE,
        "config/routes.rb"                          => "Rails.application.routes.draw do\n" + (0...n).join { |i| "  post \"/a#{i}\", to: \"big#a#{i}\"\n" } + "end\n",
        "app/controllers/application_controller.rb" => "class ApplicationController < ActionController::Base\nend\n",
        "app/controllers/big_controller.rb"         => "class BigController < ApplicationController\n#{actions}  private\n\n  def allowed\n    %i[title body]\n  end\nend\n",
      }
    end
    small = app.call(300)
    large = app.call(1200)
    scan_ruby_tree(small)
    small_time = measure_without_gc { scan_ruby_tree(small) }
    endpoints = [] of Endpoint
    large_time = measure_without_gc { endpoints = scan_ruby_tree(large) }
    endpoints.size.should eq 1200
    param_names(find_ep(endpoints, "POST", "/a1198"), "form").should eq(%w[body title])
    param_names(find_ep(endpoints, "POST", "/a1199"), "form").should be_empty
    (large_time / small_time).should be < 10
  end
end

describe "Ruby precision integration" do
  it "scans percent and regex Sinatra routes with request and JSON alias fields" do
    endpoints = scan_ruby_tree({
      "Gemfile" => SINATRA_GEMFILE,
      "app.rb"  => <<-RUBY,
        require 'sinatra'
        get %q{/search} do
          params.dig(:filter, :name)
          cookies.fetch(:session)
          headers['X-Response'] = 'set'
        end
        post /\\/payload/ do
          io = request.body
          data = JSON.parse(io.read)
          rows.each { |data| data[:local] }
          data[:server] = data[:title]
        end
        RUBY
    })
    endpoints.size.should eq(2)
    search = find_ep(endpoints, "GET", "/search")
    param_names(search, "query").should eq(["filter"])
    param_names(search, "cookie").should eq(["session"])
    param_names(search, "header").should be_empty
    param_names(find_ep(endpoints, "POST", "/payload"), "json").should eq(["title"])
  end

  it "maps Grape dig and header fetch reads without response writes" do
    endpoints = scan_ruby_tree({
      "Gemfile" => "gem 'grape'\n",
      "api.rb"  => <<-RUBY,
        class API < Grape::API
          get '/search' do
            params.dig(:filter, :name)
            headers.fetch('X-Trace')
            headers['X-Response'] = 'set'
          end
        end
        RUBY
    })
    search = find_ep(endpoints, "GET", "/search")
    param_names(search, "query").should eq(["filter"])
    param_names(search, "header").should eq(["X-Trace"])
  end

  it "reads custom Roda request chains with dig and fetch" do
    endpoints = scan_ruby_tree({
      "Gemfile" => "gem 'roda'\n",
      "app.rb"  => <<-RUBY,
        require 'roda'
        class App < Roda
          route do |r|
            r.get 'search' do
              r.params.dig(:filter, :name)
              r.cookies.fetch(:session)
            end
          end
        end
        RUBY
    })
    search = find_ep(endpoints, "GET", "/search")
    param_names(search, "query").should eq(["filter"])
    param_names(search, "cookie").should eq(["session"])
  end

  it "retains WEBrick request parameter names and excludes response header writes" do
    endpoints = scan_ruby_tree({
      "app.rb" => <<-RUBY,
        require 'webrick'
        server = WEBrick::HTTPServer.new
        server.mount_proc('/search') do |req, res|
          req.query.dig('filter')
          req.header.fetch('x-trace')
          res['x-response'] = 'set'
        end
        RUBY
    })
    search = find_ep(endpoints, "GET", "/search")
    param_names(search, "query").should eq(["filter"])
    param_names(search, "header").should eq(["x-trace"])
  end
end
