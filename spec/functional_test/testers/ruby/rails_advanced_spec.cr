require "../../func_spec.cr"
require "../../../../src/cli/inspect"

# Regression test for #1358: Rails routes.rb DSL features (namespace, scope,
# nested resources, member/collection, only:/except:, controller: override,
# root, devise_for, mount, hash-rocket form) must be parsed correctly. Also
# covers #1359: custom controller actions (member/collection + `to:`/=>
# controller#action) must surface with their per-action params.
expected_endpoints = [
  # root "home#index"
  Endpoint.new("/", "GET"),

  # Local string variable + `#{var}` interpolation: the analyzer
  # captures `base_c_route = "..."` and substitutes the literal in
  # subsequent route declarations. Discourse's chat plugin
  # depends on this resolution to avoid phantom `/#{base_c_route}/...`
  # entries.
  Endpoint.new("/c/:channel_title/:channel_id/:message_id", "GET", [Param.new("channel_id", "", "path"), Param.new("channel_title", "", "path"), Param.new("message_id", "", "path")]),
  Endpoint.new("/c/:channel_title/:channel_id/messages", "POST", [Param.new("channel_id", "", "path"), Param.new("channel_title", "", "path")]),

  # `#{ENV.fetch('URL_COMPONENT', 'bb')}` interpolation embeds quotes; the
  # path must be captured whole (placeholdered), not truncated mid-quote.
  Endpoint.new("/{ENV.fetch}/:area", "GET", [Param.new("area", "", "path")]),

  # namespace :admin do resources :reports end
  Endpoint.new("/admin/reports", "GET"),
  Endpoint.new("/admin/reports/:id", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/admin/reports", "POST"),
  Endpoint.new("/admin/reports/:id", "PUT", [Param.new("id", "", "path")]),
  Endpoint.new("/admin/reports/:id", "PATCH", [Param.new("id", "", "path")]),
  Endpoint.new("/admin/reports/:id", "DELETE", [Param.new("id", "", "path")]),

  # member/collection actions on namespaced resource. #1359: action-scoped
  # headers must surface on the custom-action endpoint (previously dropped
  # because the controller scan only switched action context on 5 REST names).
  Endpoint.new("/admin/refunds/:id/change_status", "POST", [
    Param.new("X-Refund-Reason", "", "header"),
    Param.new("status", "", "form"),
    Param.new("id", "", "path"),
  ]),
  # DELETE custom action — no shared body params, only the action's headers.
  Endpoint.new("/admin/refunds/:id/purge", "DELETE", [
    Param.new("X-Confirm", "", "header"),
    Param.new("id", "", "path"),
  ]),
  # `permit("note", "kind")` (string form) and member POST verb.
  Endpoint.new("/admin/refunds/:id/update_metadata", "POST", [
    Param.new("note", "", "form"),
    Param.new("kind", "", "form"),
    Param.new("id", "", "path"),
  ]),
  Endpoint.new("/admin/refunds/new_list", "GET", [
    Param.new("X-Page", "", "header"),
  ]),

  # Namespaced `to: "ctrl#action"` resolves against `admin/monitor_controller.rb`,
  # not the root-level `monitor_controller.rb`. Also exercises `params["id"]`
  # (string-key form).
  Endpoint.new("/admin/monitor/heartbeat", "GET", [
    Param.new("X-Heartbeat", "", "header"),
    Param.new("id", "", "query"),
  ]),

  # Keyword-block guard: route inside `if ENV["DEBUG_ROUTES"]` and the route
  # after the `end` both stay under `/admin`.
  Endpoint.new("/admin/debug/echo", "GET", [Param.new("X-Heartbeat", "", "header"), Param.new("id", "", "query")]),
  Endpoint.new("/admin/after_conditional", "GET", [Param.new("X-Heartbeat", "", "header"), Param.new("id", "", "query")]),

  # #3267: bare one-segment routes bind to the namespace's own controller.
  Endpoint.new("/admin/dashboard", "GET", [Param.new("page", "", "query")]),
  Endpoint.new("/admin/rebuild", "POST", [Param.new("target", "", "form")]),
  # Rails reads the dash as an underscore: admin#with_dash.
  Endpoint.new("/admin/with-dash", "GET", [Param.new("dash_mode", "", "query")]),

  # Parenthesized namespace with path override keeps the controller namespace
  # while changing the URL prefix.
  Endpoint.new("/sekret/reports", "GET"),
  Endpoint.new("/sekret/reports/:id", "GET", [Param.new("id", "", "path")]),

  # scope module/path variants resolve controller params through admin/.
  Endpoint.new("/backoffice/heartbeat", "GET", [
    Param.new("X-Heartbeat", "", "header"),
    Param.new("id", "", "query"),
  ]),
  Endpoint.new("/module_ping", "GET", [
    Param.new("X-Heartbeat", "", "header"),
    Param.new("id", "", "query"),
  ]),

  # controller block + action-symbol hash rocket.
  Endpoint.new("/controller_ping", "GET", [
    Param.new("X-Ping", "", "header"),
  ]),

  # scope :api do resources :items, only: [:index, :show] end
  Endpoint.new("/api/items", "GET"),
  Endpoint.new("/api/items/:id", "GET", [Param.new("id", "", "path")]),

  # scope path: "internal" do resources :statements, except: [:destroy] end
  Endpoint.new("/internal/statements", "GET"),
  Endpoint.new("/internal/statements/:id", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/internal/statements", "POST"),
  Endpoint.new("/internal/statements/:id", "PUT", [Param.new("id", "", "path")]),
  Endpoint.new("/internal/statements/:id", "PATCH", [Param.new("id", "", "path")]),

  # resources :scans, controller: "billing/scans", only: [:index]
  Endpoint.new("/scans", "GET"),

  # Multiline options and %i lists.
  Endpoint.new("/legacy_posts", "GET"),
  Endpoint.new("/legacy_posts/:id", "GET", [Param.new("id", "", "path")]),

  # Inline custom resource scopes: collection, implicit member, and new.
  Endpoint.new("/refunds/summary", "GET", [
    Param.new("X-Summary", "", "header"),
  ]),
  Endpoint.new("/refunds/:refund_id/preview", "GET", [
    Param.new("X-Preview", "", "header"),
    Param.new("refund_id", "", "path"),
  ]),
  Endpoint.new("/refunds/new/template", "GET", [
    Param.new("X-Template", "", "header"),
  ]),
  Endpoint.new("/refunds/inline_summary", "GET", [
    Param.new("X-Inline-Summary", "", "header"),
  ]),
  Endpoint.new("/refunds/:id/inline_preview", "POST", [
    Param.new("X-Inline-Preview", "", "header"),
    Param.new("id", "", "path"),
  ]),

  # Rails concerns: `concern :commentable do resources :comments end`
  # should not emit top-level `/comments` routes, and applying the concern
  # with `resources :posts, concerns: :commentable` should emit nested
  # comments and preserve nested resources inside the concern.
  Endpoint.new("/posts", "GET"),
  Endpoint.new("/posts/:id", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/posts", "POST"),
  Endpoint.new("/posts/:id", "PUT", [Param.new("id", "", "path")]),
  Endpoint.new("/posts/:id", "PATCH", [Param.new("id", "", "path")]),
  Endpoint.new("/posts/:id", "DELETE", [Param.new("id", "", "path")]),
  Endpoint.new("/posts/:post_id/comments", "GET", [Param.new("post_id", "", "path")]),
  Endpoint.new("/posts/:post_id/comments/:id", "GET", [Param.new("id", "", "path"), Param.new("post_id", "", "path")]),
  Endpoint.new("/posts/:post_id/comments/:comment_id/likes", "GET", [Param.new("comment_id", "", "path"), Param.new("post_id", "", "path")]),
  Endpoint.new("/posts/:post_id/comments/:comment_id/likes/:id", "GET", [Param.new("comment_id", "", "path"), Param.new("id", "", "path"), Param.new("post_id", "", "path")]),

  # A concern's member/collection verbs apply to the resource naming it,
  # and `with_options only: [:index], concerns:` reaches `resources :tags`
  # (so no `show`, though the controller defines one).
  Endpoint.new("/trends/tags", "GET"),
  Endpoint.new("/trends/tags/:id/approve", "POST", [
    Param.new("id", "", "path"),
  ]),
  Endpoint.new("/trends/tags/batch", "POST"),
  Endpoint.new("/trends/merged", "GET", [
    Param.new("X-Merge-Token", "", "header"),
  ]),

  # `show`/`update` live only in the parent Preferences::BaseController.
  Endpoint.new("/preferences/notifications", "GET"),
  Endpoint.new("/preferences/notifications", "PUT", [
    Param.new("locale", "", "form"),
  ]),
  Endpoint.new("/preferences/notifications", "PATCH", [
    Param.new("locale", "", "form"),
  ]),

  # hash-rocket and to: forms. #1359: `=> "ctrl#action"` / `to: "ctrl#action"`
  # resolves the controller and attaches the action's params.
  Endpoint.new("/up", "GET", [
    Param.new("X-Health", "", "header"),
  ]),
  Endpoint.new("/ping", "GET", [
    Param.new("X-Ping", "", "header"),
  ]),
  Endpoint.new("/legacy_ping", "GET", [
    Param.new("X-Ping", "", "header"),
  ]),

  # `(.:format)` is dropped; `(/:section)` answers with and without it.
  Endpoint.new("/feed", "GET", [
    Param.new("X-Ping", "", "header"),
  ]),
  Endpoint.new("/report/rss", "GET", [
    Param.new("X-Ping", "", "header"),
  ]),
  Endpoint.new("/report/:section/rss", "GET", [
    Param.new("X-Ping", "", "header"),
    Param.new("section", "", "path"),
  ]),
  # Adjacent groups fill in order: never `/archive/:month`.
  Endpoint.new("/archive", "GET", [Param.new("X-Ping", "", "header")]),
  Endpoint.new("/archive/:year", "GET", [Param.new("X-Ping", "", "header"), Param.new("year", "", "path")]),
  Endpoint.new("/archive/:year/:month", "GET", [Param.new("X-Ping", "", "header"), Param.new("month", "", "path"), Param.new("year", "", "path")]),
  Endpoint.new("/localized_ping", "GET", [
    Param.new("X-Ping", "", "header"),
  ]),

  # `%w[browse annotate].each do |action|` unrolls to one route per literal
  # element with `#{action}` substituted — never leaking raw Ruby or a
  # fabricated `{action}` path param into the URL.
  Endpoint.new("/repo/:id/browse", "GET", [
    Param.new("X-Ping", "", "header"),
    Param.new("id", "", "path"),
  ]),
  Endpoint.new("/repo/:id/annotate", "GET", [
    Param.new("X-Ping", "", "header"),
    Param.new("id", "", "path"),
  ]),

  # devise_for :users — sample of generated routes. No app/models/user.rb
  # in this fixture, so every default Devise module's routes are kept (and
  # opt-in :omniauthable is not).
  Endpoint.new("/users/sign_in", "GET"),
  Endpoint.new("/users/sign_in", "POST", [
    Param.new("email", "", "form"),
    Param.new("password", "", "form"),
  ]),
  Endpoint.new("/users/sign_out", "DELETE"),
  Endpoint.new("/users/sign_up", "GET"),
  Endpoint.new("/users/cancel", "GET"),
  Endpoint.new("/users", "POST", [
    Param.new("email", "", "form"),
    Param.new("password", "", "form"),
    Param.new("password_confirmation", "", "form"),
  ]),
  Endpoint.new("/users/password/new", "GET"),
  Endpoint.new("/users/confirmation", "POST", [
    Param.new("email", "", "form"),
  ]),
  Endpoint.new("/users/unlock", "POST", [
    Param.new("email", "", "form"),
  ]),

  # devise_for :admins, only: [:sessions] and
  # devise_for :members, only: [:sessions, :registrations], skip: [:registrations]
  Endpoint.new("/admins/sign_in", "GET"),
  Endpoint.new("/admins/sign_in", "POST", [
    Param.new("email", "", "form"),
    Param.new("password", "", "form"),
  ]),
  Endpoint.new("/admins/sign_out", "DELETE"),
  Endpoint.new("/members/sign_in", "GET"),
  Endpoint.new("/members/sign_in", "POST", [
    Param.new("email", "", "form"),
    Param.new("password", "", "form"),
  ]),
  Endpoint.new("/members/sign_out", "DELETE"),

  # devise_scope :user do get 'login', to: 'devise/sessions#new' end
  Endpoint.new("/login", "GET"),

  # mount Sidekiq::Web, at: "/sidekiq"
  Endpoint.new("/sidekiq", "GET"),

  # Hash-rocket `scope :module =>`, `namespace ..., :module =>`, a slashed
  # controller inside a namespace and `namespace ..., :path => ""`.
  Endpoint.new("/api/0.6/changeset/:id", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/api/0.6/changeset/:changeset_id/download", "GET", [
    Param.new("Accept", "", "header"),
    Param.new("Accept-Language", "", "header"),
    Param.new("Content-Type", "", "header"),
    Param.new("changeset_id", "", "path"),
  ]),
  Endpoint.new("/api/0.6/changeset/:changeset_id/hide", "POST", [Param.new("changeset_id", "", "path")]),
  Endpoint.new("/profile/description", "GET"),
  Endpoint.new("/profile", "GET"),
  Endpoint.new("/feeds/legacy", "GET"),

  # Parenthesized/multiline explicit route and Rails draw files.
  Endpoint.new("/split", "GET", [
    Param.new("X-Ping", "", "header"),
  ]),
  Endpoint.new("/drawn/health", "GET", [
    Param.new("X-Ping", "", "header"),
  ]),
  Endpoint.new("/v1/drawn/health", "GET", [
    Param.new("X-Ping", "", "header"),
  ]),
  Endpoint.new("/v2/drawn/health", "GET", [
    Param.new("X-Ping", "", "header"),
  ]),
]

# Locking the total count ensures only:/except: filters drop the expected
# endpoints (e.g. no POST /api/items, no DELETE /internal/statements, no
# /scans/:id) and devise_for emits its full route set.
total_endpoints = 1 +  # root
                  2 +  # `#{base_c_route}` interpolation resolved to 2 routes
                  1 +  # `#{ENV.fetch(...)}` nested-quote interpolation placeholder
                  6 +  # admin/reports
                  4 +  # admin/refunds member (change_status, purge, update_metadata) + collection (new_list)
                  1 +  # admin/monitor/heartbeat (namespaced `to:`)
                  2 +  # admin debug/echo (inside if-block) + after_conditional (keeps /admin)
                  3 +  # admin dashboard/rebuild/with-dash -> AdminController
                  2 +  # namespace path override reports
                  2 +  # scope module/path explicit routes
                  1 +  # controller block route
                  2 +  # api/items only:[index,show]
                  5 +  # internal/statements except:[destroy]
                  1 +  # /scans only:[index] via controller override
                  2 +  # multiline resources options
                  5 +  # inline collection/member/new custom routes
                  6 +  # posts
                  4 +  # posts/:post_id/comments + nested likes from concern
                  3 +  # trends/tags index + concern member approve + collection batch
                  1 +  # trends/merged -> tags#merged?
                  3 +  # preferences/notifications show/update inherited from base
                  3 +  # /up + /ping + legacy string-via match
                  7 +  # optional-segment routes /feed + /report(/:section)/rss + /archive(/:year)(/:month) + optional scope
                  2 +  # %w[browse annotate].each unrolled to /repo/:id/browse + /annotate
                  21 + # devise_for :users (default table, model not in scan)
                  8 +  # devise_for :operators (model in app/models/accounts/: sessions + passwords only)
                  21 + # devise_for :managers (only a namespaced Admin::Manager in the scan: default table)
                  3 +  # devise_for :admins, only: [:sessions]
                  3 +  # devise_for :members, only: [:sessions, :registrations], skip: [:registrations]
                  1 +  # devise_scope :user do get 'login', ... end
                  1 +  # mount sidekiq
                  1 +  # multiline parenthesized get
                  6 +  # module:/path: "" namespaces and scopes (hash-rocket)
                  3    # draw :external at root and under two scopes

tester = FunctionalTester.new("fixtures/ruby/rails_advanced/", {
  :techs     => 1,
  :endpoints => total_endpoints,
}, expected_endpoints)
tester.perform_tests

it "expands adjacent optional groups in order only", tags: "functional" do
  tester.app.endpoints.map(&.url).should_not contain("/archive/:month")
end

it "binds a namespace's bare one-segment route to the namespace controller", tags: "functional" do
  dashboard = tester.app.endpoints.find! { |e| e.url == "/admin/dashboard" && e.method == "GET" }
  handler = dashboard.handler.not_nil!
  handler.name.should eq("admin#dashboard")
  handler.path.to_s.should end_with("app/controllers/admin_controller.rb")
end

it "points an inherited action's handler at the parent's def", tags: "functional" do
  update = tester.app.endpoints.find { |e| e.url == "/preferences/notifications" && e.method == "PATCH" }
  update.should_not be_nil
  handler = update.not_nil!.handler.not_nil!
  handler.name.should eq("notifications#update")
  handler.path.to_s.should end_with("app/controllers/preferences/base_controller.rb")
  handler.line.should eq(4)
end

it "reaches inherited actions from the routed controller in live and saved scans", tags: "functional" do
  scanned = tester.app.endpoints
  saved = Array(Endpoint).from_json(scanned.to_json)

  [scanned, saved].each do |endpoints|
    rows = Noir::CLI::Inspect.reach(endpoints, "preferences/notifications_controller.rb", 1, false)
    rows.map { |row| "#{row.method} #{row.url}" }.sort!.should eq([
      "GET /preferences/notifications",
      "PATCH /preferences/notifications",
      "PUT /preferences/notifications",
    ])
    rows.each do |row|
      evidence = row.via.first
      row.via.size.should eq(1)
      evidence.kind.should eq("dispatch")
      evidence.path.to_s.should end_with("preferences/notifications_controller.rb")
      row.nearest_line.should be_nil
    end

    definitions = Noir::CLI::Inspect.reach(endpoints, "preferences/base_controller.rb", 4, false)
    update = definitions.find!(&.method.==("PATCH"))
    update.via.find!(&.kind.==("handler")).line.should eq(4)
    update.via.none?(&.kind.==("dispatch")).should be_true
  end
end

it "resolves a `?` action to its `def`", tags: "functional" do
  merged = tester.app.endpoints.find { |e| e.url == "/trends/merged" && e.method == "GET" }
  merged.should_not be_nil
  handler = merged.not_nil!.handler.not_nil!
  handler.name.should eq("tags#merged?")
  handler.path.to_s.should end_with("app/controllers/trends/tags_controller.rb")
  handler.line.should eq(15)
end

it "resolves a slashed controller inside a namespace under that namespace's module", tags: "functional" do
  hide = tester.app.endpoints.find! { |e| e.url == "/api/0.6/changeset/:changeset_id/hide" }
  handler = hide.handler.not_nil!
  handler.path.to_s.should end_with("app/controllers/api/changesets/visibilities_controller.rb")
  handler.line.should eq(4)
end

it "names Rack-spelled headers and drops the HTTP_VERSION server variable", tags: "functional" do
  download = tester.app.endpoints.find! { |e| e.url == "/api/0.6/changeset/:changeset_id/download" }
  download.params.select(&.param_type.==("header")).map(&.name).sort!.should eq(["Accept", "Accept-Language", "Content-Type"])
end

it "reads the devise line of a model kept in an app/models subfolder", tags: "functional" do
  urls = tester.app.endpoints.map(&.url).select(&.starts_with?("/operators"))
  urls.should_not be_empty
  urls.any?(&.includes?("/unlock")).should be_false
  urls.any?(&.includes?("/confirmation")).should be_false
  urls.any?(&.includes?("/sign_up")).should be_false
end

it "does not take a namespaced model for the top-level devise scope", tags: "functional" do
  urls = tester.app.endpoints.map(&.url)
  urls.should contain("/managers/unlock")
end
