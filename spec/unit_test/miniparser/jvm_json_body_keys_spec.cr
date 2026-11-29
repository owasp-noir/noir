require "spec"
require "../../../src/miniparsers/jvm_ts_helpers"

describe "Noir::JvmTsHelpers.extract_json_body_keys" do
  httpserver_body = /getRequestBody\s*\(\s*\)/
  spark_body = /\b(?:body|bodyAsBytes)\s*\(\s*\)/

  it "extracts org.json.JSONObject keys parsed from getRequestBody()" do
    code = <<-JAVA
      if ("POST".equals(exchange.getRequestMethod())) {
          String body = new String(exchange.getRequestBody().readAllBytes());
          JSONObject json = new JSONObject(body);
          String secret = json.getString("secret");
          String orderId = json.getString("orderId");
          int count = json.optInt("count", 0);
          boolean hasFlag = json.has("flag");
      }
      JAVA

    Noir::JvmTsHelpers.extract_json_body_keys(code, httpserver_body).should eq(["secret", "orderId", "count", "flag"])
  end

  it "extracts Gson JsonParser keys from req.body()" do
    code = <<-JAVA
      var json = JsonParser.parseString(req.body()).getAsJsonObject();
      String secret = json.get("secret").getAsString();
      String orderId = json.get("orderId").getAsString();
      return "ok";
      JAVA

    Noir::JvmTsHelpers.extract_json_body_keys(code, spark_body).should eq(["secret", "orderId"])
  end

  it "extracts Jackson ObjectMapper readTree keys and Map containsKey" do
    code = <<-JAVA
      JsonNode node = mapper.readTree(req.body());
      String event = node.path("event").asText();
      if (node.hasNonNull("signature")) {
          verify(node.get("signature").asText());
      }
      Map<String, Object> raw = mapper.readValue(req.bodyAsBytes(), Map.class);
      if (raw.containsKey("timestamp")) {
          log(raw.get("timestamp"));
      }
      JAVA

    Noir::JvmTsHelpers.extract_json_body_keys(code, spark_body).should eq(["event", "signature", "timestamp"])
  end

  it "follows BufferedReader and StringBuilder chains" do
    code = <<-JAVA
      BufferedReader br = new BufferedReader(new InputStreamReader(exchange.getRequestBody(), "UTF-8"));
      StringBuilder sb = new StringBuilder();
      String line;
      while ((line = br.readLine()) != null) {
          sb.append(line);
      }
      JSONObject obj = new JSONObject(sb.toString());
      String token = obj.getString("token");
      JAVA

    Noir::JvmTsHelpers.extract_json_body_keys(code, httpserver_body).should eq(["token"])
  end

  it "extracts keys from inline parser wrappers without a local variable" do
    code = <<-JAVA
      String a = new JSONObject(new String(exchange.getRequestBody().readAllBytes())).getString("secret");
      String b = JsonParser.parseString(req.body()).getAsJsonObject().get("orderId").getAsString();
      JAVA

    Noir::JvmTsHelpers.extract_json_body_keys(code, httpserver_body).should eq(["secret"])
    Noir::JvmTsHelpers.extract_json_body_keys(code, spark_body).should eq(["orderId"])
  end

  it "does not flatten nested JSON keys, charsets, or unrelated maps" do
    code = <<-JAVA
      String body = new String(exchange.getRequestBody().readAllBytes());
      byte[] bytes = body.getBytes("UTF-8");
      String unrelated = otherMap.get("ignored");
      JSONObject json = new JSONObject(body);
      JSONObject data = json.getJSONObject("data");
      String nested = data.getString("nestedId");
      JAVA

    Noir::JvmTsHelpers.extract_json_body_keys(code, httpserver_body).should eq(["data"])
  end
end
