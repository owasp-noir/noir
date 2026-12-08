require "../../../spec_helper"
require "../../../../src/models/endpoint"
require "../../../../src/models/tagger"
require "../../../../src/tagger/rule_tagger"
require "../../../../src/tagger/taggers/*"

private def hardening_tagger_options
  {
    "debug"   => YAML::Any.new(false),
    "verbose" => YAML::Any.new(false),
    "color"   => YAML::Any.new(false),
    "nolog"   => YAML::Any.new(false),
  }
end

describe "Tagger core and general tagger hardening" do
  describe "NoirTagRules.url_parts" do
    it "strips query strings, fragments, and HTTP/WS hostnames" do
      NoirTagRules.url_parts("/api/api-keys?scope=read#top").should eq(%w[api api keys])
      NoirTagRules.url_parts("https://admin.example.com/api/posts?admin=1").should eq(%w[api posts])
      NoirTagRules.url_parts("wss://auth.example.com/chat").should eq(%w[chat])
    end

    it "drops custom URI schemes while preserving path tokens" do
      NoirTagRules.url_parts("cli://tools/settings").should eq(%w[tools settings])
      NoirTagRules.url_parts("mcp://tools/run-cron").should eq(%w[tools run cron])
    end

    it "retains route syntax and the segments after an optional parameter or regex group" do
      NoirTagRules.url_parts("/users/:id?/settings?scope=read#top").should eq(%w[users :id? settings])
      NoirTagRules.url_parts("/users/{id?}/settings?preview").should eq(%w[users {id?} settings])
      NoirTagRules.url_parts("/(?:api|svc)/settings").should eq(%w[(?:api|svc) settings])
    end
  end

  describe "McpTagger" do
    it "tags native MCP protocol endpoints and skips static assets" do
      tagger = McpTagger.new(hardening_tagger_options)
      native = Endpoint.new("tools/search", "MCP")
      native.protocol = "mcp"
      asset = Endpoint.new("/static/js/mcp.js", "GET")
      tagger.perform([native, asset])

      native.tags.any? { |t| t.name == "mcp" }.should be_true
      asset.tags.any? { |t| t.name == "mcp" }.should be_false
    end
  end

  describe "JwtTagger" do
    it "recognizes camelCase token params and ignores push/payment tokens and auth hosts" do
      tagger = JwtTagger.new(hardening_tagger_options)
      camel = Endpoint.new("/api/session", "POST", [
        Param.new("accessToken", "", "json"),
        Param.new("refreshToken", "", "json"),
      ])
      push = Endpoint.new("/api/auth/devices", "POST", [
        Param.new("deviceToken", "", "json"),
        Param.new("fcmToken", "", "json"),
      ])
      payment = Endpoint.new("/api/token/charge", "POST", [
        Param.new("stripeToken", "", "json"),
      ])
      host_only = Endpoint.new("https://auth.example.com/api/items", "GET", [
        Param.new("token", "", "query"),
      ])
      tagger.perform([camel, push, payment, host_only])

      camel.tags.any? { |t| t.name == "jwt" }.should be_true
      push.tags.any? { |t| t.name == "jwt" }.should be_false
      payment.tags.any? { |t| t.name == "jwt" }.should be_false
      host_only.tags.any? { |t| t.name == "jwt" }.should be_false
    end
  end

  describe "FileUploadTagger" do
    it "recognizes camelCase fileName and profileFile form params" do
      tagger = FileUploadTagger.new(hardening_tagger_options)
      ep1 = Endpoint.new("/api/submit", "POST", [Param.new("fileName", "", "form")])
      ep2 = Endpoint.new("/api/submit", "POST", [Param.new("profileFile", "", "form")])
      download = Endpoint.new("/api/download", "POST", [Param.new("fileName", "", "form")])
      tagger.perform([ep1, ep2, download])

      ep1.tags.any? { |t| t.name == "file_upload" }.should be_true
      ep2.tags.any? { |t| t.name == "file_upload" }.should be_true
      download.tags.any? { |t| t.name == "file_upload" }.should be_false
    end
  end

  describe "AccountRecoveryTagger" do
    it "recognizes camelCase params, deduplicates morphological weak pairs, and skips static assets" do
      tagger = AccountRecoveryTagger.new(hardening_tagger_options)
      camel = Endpoint.new("/api/me", "POST", [Param.new("newPassword", "", "json")])
      morph = Endpoint.new("/api/verification/verify", "POST")
      asset = Endpoint.new("/static/js/password-reset.js", "GET")
      tagger.perform([camel, morph, asset])

      camel.tags.any? { |t| t.name == "account_recovery" }.should be_true
      morph.tags.any? { |t| t.name == "account_recovery" }.should be_false
      asset.tags.any? { |t| t.name == "account_recovery" }.should be_false
    end
  end

  describe "OAuthTagger" do
    it "recognizes camelCase params and skips static assets on URL-only matches" do
      tagger = OAuthTagger.new(hardening_tagger_options)
      camel = Endpoint.new("/api/login", "POST", [
        Param.new("clientId", "", "json"),
        Param.new("redirectUri", "", "json"),
        Param.new("responseType", "", "json"),
      ])
      asset1 = Endpoint.new("/static/oauth/login.js", "GET")
      asset2 = Endpoint.new("/js/auth/callback.js", "GET")
      tagger.perform([camel, asset1, asset2])

      camel.tags.any? { |t| t.name == "oauth" }.should be_true
      asset1.tags.any? { |t| t.name == "oauth" }.should be_false
      asset2.tags.any? { |t| t.name == "oauth" }.should be_false
    end
  end

  describe "ApiDocsTagger" do
    it "strips host/query, skips static assets, and requires adjacent openapi/api segments" do
      tagger = ApiDocsTagger.new(hardening_tagger_options)
      fp_open_api_item = Endpoint.new("/v1/open-api/items/report.json", "GET")
      fp_forms_schema = Endpoint.new("/api/forms/v1/schema", "GET")
      fp_host = Endpoint.new("https://swagger.example.com/api/users", "GET")
      fp_asset = Endpoint.new("/static/js/swagger-ui.js", "GET")
      tp_spec = Endpoint.new("/openapi/v1.json", "GET")
      tp_schema = Endpoint.new("/api/v1/schema", "GET")
      tagger.perform([fp_open_api_item, fp_forms_schema, fp_host, fp_asset, tp_spec, tp_schema])

      fp_open_api_item.tags.any? { |t| t.name == "api_docs" }.should be_false
      fp_forms_schema.tags.any? { |t| t.name == "api_docs" }.should be_false
      fp_host.tags.any? { |t| t.name == "api_docs" }.should be_false
      fp_asset.tags.any? { |t| t.name == "api_docs" }.should be_false
      tp_spec.tags.any? { |t| t.name == "api_docs" }.should be_true
      tp_schema.tags.any? { |t| t.name == "api_docs" }.should be_true
    end
  end

  describe "DebugTagger" do
    it "skips CLI endpoints, static assets, HTTP hostnames, and singular/plural weak pairs" do
      tagger = DebugTagger.new(hardening_tagger_options)
      cli = Endpoint.new("cli://mytool/run", "CLI", [Param.new("debug", "", "flag")])
      cli.protocol = "cli"
      host = Endpoint.new("https://internal.example.com/api/posts", "GET")
      morph = Endpoint.new("/api/monitoring/monitor", "GET")
      asset = Endpoint.new("/static/js/debug.js", "GET")
      camel = Endpoint.new("/api/status", "GET", [Param.new("debugMode", "", "query")])
      tagger.perform([cli, host, morph, asset, camel])

      cli.tags.any? { |t| t.name == "debug" }.should be_false
      host.tags.any? { |t| t.name == "debug" }.should be_false
      morph.tags.any? { |t| t.name == "debug" }.should be_false
      asset.tags.any? { |t| t.name == "debug" }.should be_false
      camel.tags.any? { |t| t.name == "debug" }.should be_true
    end
  end

  describe "GraphqlTagger" do
    it "supports operation_name, skips static assets and hostnames, and requires full /gql segment" do
      tagger = GraphqlTagger.new(hardening_tagger_options)
      snake = Endpoint.new("/api/query", "POST", [
        Param.new("query", "", "json"),
        Param.new("operation_name", "", "json"),
      ])
      fp_gql_hyphen = Endpoint.new("/api/gql-docs", "GET")
      fp_host = Endpoint.new("https://graphql.example.com/health", "GET")
      fp_asset = Endpoint.new("/static/js/graphql.js", "GET")
      tp_gql = Endpoint.new("/api/gql", "POST")
      tagger.perform([snake, fp_gql_hyphen, fp_host, fp_asset, tp_gql])

      snake.tags.any? { |t| t.name == "graphql" }.should be_true
      fp_gql_hyphen.tags.any? { |t| t.name == "graphql" }.should be_false
      fp_host.tags.any? { |t| t.name == "graphql" }.should be_false
      fp_asset.tags.any? { |t| t.name == "graphql" }.should be_false
      tp_gql.tags.any? { |t| t.name == "graphql" }.should be_true
    end
  end

  describe "HuntParamTagger" do
    it "splits acronym camelCase tokens and matches dotted .id suffixes" do
      tagger = HuntParamTagger.new(hardening_tagger_options)
      ep = Endpoint.new("/api/fetch", "GET", [
        Param.new("APIUrl", "", "query"),
        Param.new("user.id", "", "query"),
      ])
      tagger.perform([ep])

      ep.params[0].tags.any? { |t| t.name == "ssrf" }.should be_true
      ep.params[1].tags.any? { |t| t.name == "idor" }.should be_true
    end
  end

  describe "PiiTagger" do
    it "matches card_holder_name and prefixed multi-word PII phrases" do
      tagger = PiiTagger.new(hardening_tagger_options)
      ep1 = Endpoint.new("/api/pay", "POST", [Param.new("cardHolderName", "", "json")])
      ep2 = Endpoint.new("/api/apply", "POST", [Param.new("applicantDateOfBirth", "", "json")])
      ep3 = Endpoint.new("/api/payout", "POST", [Param.new("customerBankAccountNumber", "", "json")])
      tagger.perform([ep1, ep2, ep3])

      ep1.tags.any? { |t| t.name == "pii" }.should be_true
      ep2.tags.any? { |t| t.name == "pii" }.should be_true
      ep3.tags.any? { |t| t.name == "pii" }.should be_true
    end
  end
end
