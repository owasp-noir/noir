require "../../spec_helper"
require "../../../src/utils/redact"

private def any(value : String) : YAML::Any
  YAML::Any.new(value)
end

private def list(*values : String) : YAML::Any
  YAML::Any.new(values.map { |v| YAML::Any.new(v) }.to_a)
end

describe Noir::Redact do
  it "masks the whole ai_key, but leaves an unset one empty" do
    Noir::Redact.option("ai_key", any("SECRETKEY123")).should eq("***")
    Noir::Redact.option("ai_key", any("")).should eq("")
    Noir::Redact.option("ai_key", YAML::Any.new(nil)).should eq("")
    Noir::Redact.option("ai_key", YAML::Any.new(false)).should eq("***")
  end

  it "keeps header and cookie names but hides their values" do
    out = Noir::Redact.option("probe_header", list("Authorization: Bearer TOPSECRET", "X-Api-Key=k"))
    out.should eq(%(["Authorization: ***", "X-Api-Key=***"]))
    Noir::Redact.option("set_pvalue_cookie", list("session=abc")).should eq(%(["session=***"]))
    Noir::Redact.option("set_pvalue_header", list("X-Tok:abc")).should eq(%(["X-Tok:***"]))
  end

  it "preserves list formatting and escapes names after masking" do
    names = list("한글: example", "a\"b=demo", "c\\d:demo", "e\nf=example")
    expected = ["한글: ***", "a\"b=***", "c\\d:***", "e\nf=***"]
    Noir::Redact.option("set_pvalue_header", names).should eq(expected.to_s)
    Noir::Redact.option("probe_header", YAML::Any.new([] of YAML::Any)).should eq("[]")
  end

  it "keeps unexpected credential shapes out of logs" do
    nested = list("Private: example")
    mixed = YAML::Any.new([any("Name: example"), nested, YAML::Any.new(nil)])
    Noir::Redact.option("set_pvalue_cookie", mixed).should eq(%(["Name: ***", "***", "***"]))
    Noir::Redact.option("probe_header", any("Name: example")).should eq("***")
    Noir::Redact.option("probe_header", YAML::Any.new(nil)).should eq("")
    Noir::Redact.option("set_pvalue_header", any("")).should eq("")
  end

  it "leaves non-credential pvalue rules readable" do
    Noir::Redact.option("set_pvalue", list("id=1")).should eq(%(["id=1"]))
    Noir::Redact.option("set_pvalue_query", list("page=2")).should eq(%(["page=2"]))
  end

  it "hides the value of a malformed header with no separator" do
    Noir::Redact.named_value("Authorization Bearer xyz").should eq("Authorization ***")
    Noir::Redact.named_value("tok123").should eq("***")
    Noir::Redact.named_value(": xyz").should eq(": ***")
  end

  it "prefers an explicit separator over spaces and preserves at most one space" do
    Noir::Redact.named_value("두 단어=  first:second").should eq("두 단어= ***")
    Noir::Redact.named_value("name:other=value").should eq("name:***")
    Noir::Redact.named_value("항목 값").should eq("항목 ***")
    Noir::Redact.named_value("항목:").should eq("항목:***")
    Noir::Redact.named_value("").should eq("***")
  end

  it "masks query values of a provider URL but keeps the names" do
    Noir::Redact.option("ai_provider", any("http://au:PROVPW@127.0.0.1:1/v1?key=PROVKEY&code=C&x")).should eq("http://***@127.0.0.1:1/v1?key=***&code=***&x")
    Noir::Redact.url("Server=https://gw.test/v1?key=K, Model=m").should eq("Server=https://gw.test/v1?key=***, Model=m")
    Noir::Redact.option("ai_provider", any("openai")).should eq("openai")
  end

  it "keeps URL boundaries, flags and fragments while masking adjacent query values" do
    text = "주소 https://sample.invalid/경로?이름=값&flag&x=&y=a=b#end, https://b.invalid/a?x=1"
    masked = "주소 https://sample.invalid/경로?이름=***&flag&x=***&y=***#end, https://b.invalid/a?x=***"
    Noir::Redact.url(text).should eq(masked)
    Noir::Redact.url(masked).should eq(masked)
    Noir::Redact.url("name@example.invalid ?a=b").should eq("name@example.invalid ?a=b")
    Noir::Redact.url("https://user@sample.invalid/?flag").should eq("https://***@sample.invalid/?flag")
  end

  it "strips URL userinfo, including a raw @ in the password" do
    Noir::Redact.option("url", any("http://user:p@ss@x.com:8080/a?b=1")).should eq("http://***@x.com:8080/a?b=***")
    Noir::Redact.option("export_es", any("https://elastic:pw@[::1]:9200/idx")).should eq("https://***@[::1]:9200/idx")
    Noir::Redact.option("url", any("http://x.com/a@b")).should eq("http://x.com/a@b")
    Noir::Redact.url("via http://admin:s3cr,et@127.0.0.1:9.").should eq("via http://***@127.0.0.1:9.")
    Noir::Redact.url("https://u:p'w@host/").should eq("https://***@host/")
    Noir::Redact.url("['http://api.example.com','ops@corp.com']").should eq("['http://api.example.com','ops@corp.com']")
  end

  it "reduces a webhook URL to its origin" do
    Noir::Redact.option("export_webhook", any("https://hooks.slack.com/services/T0/B0/XYZ?x=1")).should eq("https://hooks.slack.com/***")
    Noir::Redact.option("export_webhook", any("https://hooks.example.com")).should eq("https://hooks.example.com")
  end

  it "passes ordinary options through unchanged" do
    Noir::Redact.option("format", any("json")).should eq("json")
    Noir::Redact.option("base", list("./app")).should eq(%(["./app"]))
    Noir::Redact.option("debug", YAML::Any.new(true)).should eq("true")
  end

  it "masks every occurrence of a secret in free text, but not tiny ones" do
    Noir::Redact.secret("key sk-abc123 again sk-abc123", ["sk-abc123"]).should eq("key *** again ***")
    Noir::Redact.secret("abc", ["ab", ""]).should eq("abc")
  end
end
