require "../../spec_helper"
require "file_utils"
require "../../../src/models/locator_keys"
require "../../../src/models/code_locator"
require "../../../src/analyzer/analyzers/clojure/reitit"
require "../../../src/analyzer/analyzers/clojure/pedestal"
require "../../../src/analyzer/analyzers/clojure/ring"

private def clojure_routes_from(analyzer_name : String, content : String) : Array(String)
  temp_dir = File.tempname("clojure_quote_forms_test")
  CodeLocator.instance.clear_all
  path = File.join(temp_dir, "src/app/routes.clj")
  Dir.mkdir_p(File.dirname(path))
  File.write(path, content)
  CodeLocator.instance.register_file(path, content)

  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
  endpoints = case analyzer_name
              when "reitit"
                Analyzer::Clojure::Reitit.new(options).analyze
              when "pedestal"
                Analyzer::Clojure::Pedestal.new(options).analyze
              else
                Analyzer::Clojure::Ring.new(options).analyze
              end
  endpoints ||= [] of Endpoint
  endpoints.map { |endpoint| "#{endpoint.method} #{endpoint.url}" }.sort!
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(temp_dir) if temp_dir
end

describe "Clojure route quote forms" do
  it "ignores quoted and syntax-quoted Reitit routers" do
    clojure_routes_from("reitit", <<-CLJ).should eq(["GET /live"])
      (ns app.routes (:require [reitit.ring :as ring]))
      (def app (ring/router [["/live" {:get {:handler identity}}]]))
      (def quoted (quote (ring/router [["/quoted-form" {:get {:handler identity}}]])))
      (def syntax-quoted `(ring/router [["/quoted-syntax" {:get {:handler identity}}]]))
      CLJ
  end

  it "ignores unused quoted Pedestal route tables and keeps registered syntax-quoted routes" do
    clojure_routes_from("pedestal", <<-CLJ).should eq(["GET /active-syntax", "GET /live"])
      (ns app.routes (:require [io.pedestal.http.route.definition.table :as table]))
      (def routes (table/table-routes [["/live" :get handler]]))
      (def quoted (quote (table/table-routes [["/quoted-form" :get handler]])))
      (def syntax-quoted `(table/table-routes [["/unused-syntax" :get handler]]))
      (def active-routes `[[["/active-syntax" {:get handler}]]])
      (def service {::http/routes active-routes})
      CLJ
  end

  it "ignores quoted and syntax-quoted Ring dispatch forms" do
    clojure_routes_from("ring", <<-CLJ).should eq(["GET /live"])
      (ns app.routes (:require [ring.adapter.jetty :as jetty]))
      (defn handler [request]
        (case [(:request-method request) (:uri request)]
          [:get "/live"] {:status 200}
          {:status 404})
        (quote (case [(:request-method request) (:uri request)]
                 [:get "/quoted-form"] {:status 200}))
        `(case [(:request-method request) (:uri request)]
           [:get "/quoted-syntax"] {:status 200}))
      CLJ
  end
end
