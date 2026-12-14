require "../../func_spec.cr"

# Views that take their verbs from Django itself: class views whose project
# base inherits a generic view, subclasses of Django's auth views, and the
# package URLconfs `django.contrib.auth.urls` and `allauth.urls` (default
# settings). Each route and verb was checked with `get_resolver()` on the
# fixture's range: Django 5.2.20, 6.0.11 and 6.1.4, and django-allauth
# 65.0.0, 65.5.0, 65.9.0, 65.14.0, 65.21.1, 65.22.0 and 65.23.1. Django's
# form views also accept PUT, which Noir does not report for them.
expected_endpoints = [
  # A project base over CreateView, FormView and TemplateView.
  Endpoint.new("/notes/new/", "GET"),
  Endpoint.new("/notes/new/", "POST"),
  Endpoint.new("/profile/", "GET"),
  Endpoint.new("/profile/", "POST"),
  Endpoint.new("/about/", "GET"),
  # Project mixins named like edit views (CreateTimestampMixin over ListView,
  # FormattingMixin over TemplateView) do not add POST.
  Endpoint.new("/export/", "GET"),
  Endpoint.new("/dashboard/", "GET"),
  # Subclasses of Django's auth views, directly and through a project base.
  Endpoint.new("/login/", "GET"),
  Endpoint.new("/login/", "POST"),
  Endpoint.new("/logout/", "POST"),
  Endpoint.new("/password/change/", "GET"),
  Endpoint.new("/password/change/", "POST"),
  Endpoint.new("/password/reset/", "GET"),
  Endpoint.new("/password/reset/", "POST"),
  # RedirectView redirects every verb, mounted directly, subclassed (named
  # like an edit view or not) and through a project base.
  Endpoint.new("/jump/", "GET"),
  Endpoint.new("/jump/", "POST"),
  Endpoint.new("/jump/", "PUT"),
  Endpoint.new("/jump/", "PATCH"),
  Endpoint.new("/jump/", "DELETE"),
  Endpoint.new("/go/", "GET"),
  Endpoint.new("/go/", "POST"),
  Endpoint.new("/go/", "PUT"),
  Endpoint.new("/go/", "PATCH"),
  Endpoint.new("/go/", "DELETE"),
  Endpoint.new("/hop/", "GET"),
  Endpoint.new("/hop/", "POST"),
  Endpoint.new("/hop/", "PUT"),
  Endpoint.new("/hop/", "PATCH"),
  Endpoint.new("/hop/", "DELETE"),
  # include("django.contrib.auth.urls")
  Endpoint.new("/auth/login/", "GET"),
  Endpoint.new("/auth/login/", "POST"),
  Endpoint.new("/auth/logout/", "POST"),
  Endpoint.new("/auth/password_change/", "GET"),
  Endpoint.new("/auth/password_change/", "POST"),
  Endpoint.new("/auth/password_change/done/", "GET"),
  Endpoint.new("/auth/password_reset/", "GET"),
  Endpoint.new("/auth/password_reset/", "POST"),
  Endpoint.new("/auth/password_reset/done/", "GET"),
  Endpoint.new("/auth/reset/<uidb64>/<token>/", "GET", [Param.new("uidb64", "", "path"), Param.new("token", "", "path")]),
  Endpoint.new("/auth/reset/<uidb64>/<token>/", "POST", [Param.new("uidb64", "", "path"), Param.new("token", "", "path")]),
  Endpoint.new("/auth/reset/done/", "GET"),
  # include("allauth.urls"): the routes every release from 65.0.0 to 65.23.1
  # declares. `reauthenticate/code/` and `reauthenticate/code/confirm/` came
  # in 65.22.0 and are not reported.
  Endpoint.new("/accounts/login/", "GET"),
  Endpoint.new("/accounts/login/", "POST"),
  Endpoint.new("/accounts/logout/", "GET"),
  Endpoint.new("/accounts/logout/", "POST"),
  Endpoint.new("/accounts/inactive/", "GET"),
  Endpoint.new("/accounts/signup/", "GET"),
  Endpoint.new("/accounts/signup/", "POST"),
  Endpoint.new("/accounts/reauthenticate/", "GET"),
  Endpoint.new("/accounts/reauthenticate/", "POST"),
  Endpoint.new("/accounts/email/", "GET"),
  Endpoint.new("/accounts/email/", "POST"),
  Endpoint.new("/accounts/confirm-email/", "GET"),
  Endpoint.new("/accounts/confirm-email/{key}/", "GET", [Param.new("key", "", "path")]),
  Endpoint.new("/accounts/confirm-email/{key}/", "POST", [Param.new("key", "", "path")]),
  Endpoint.new("/accounts/password/change/", "GET"),
  Endpoint.new("/accounts/password/change/", "POST"),
  Endpoint.new("/accounts/password/set/", "GET"),
  Endpoint.new("/accounts/password/set/", "POST"),
  Endpoint.new("/accounts/password/reset/", "GET"),
  Endpoint.new("/accounts/password/reset/", "POST"),
  Endpoint.new("/accounts/password/reset/done/", "GET"),
  Endpoint.new("/accounts/password/reset/key/done/", "GET"),
  Endpoint.new("/accounts/password/reset/key/{uidb36}-{*key}/", "GET", [Param.new("uidb36", "", "path"), Param.new("key", "", "path")]),
  Endpoint.new("/accounts/password/reset/key/{uidb36}-{*key}/", "POST", [Param.new("uidb36", "", "path"), Param.new("key", "", "path")]),
  Endpoint.new("/accounts/login/code/confirm/", "GET"),
  Endpoint.new("/accounts/login/code/confirm/", "POST"),
]

tester = FunctionalTester.new("fixtures/python/django_framework_views/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)
tester.perform_tests

describe "django_framework_views package URLconfs", tags: "functional" do
  it "reports no route at a package URLconf's own prefix" do
    urls = tester.endpoints.map(&.url)
    urls.should_not contain("/accounts/")
    urls.should_not contain("/auth/")
  end

  it "reports logout over POST only, as Django serves it from 5.0" do
    logout = tester.endpoints.select(&.url.in?("/logout/", "/auth/logout/"))
    logout.map { |ep| {ep.url, ep.method} }.sort!.should eq([{"/auth/logout/", "POST"}, {"/logout/", "POST"}])
  end

  it "names the package view and the include as the route's code" do
    login = tester.endpoints.find! { |ep| ep.url == "/auth/login/" && ep.method == "POST" }
    login.handler.try(&.name).should eq("django.contrib.auth.views.LoginView")
    login.details.code_paths.first.path.should end_with("project/urls.py")
    login.resolution.should be_nil
  end
end
