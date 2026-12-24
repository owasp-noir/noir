require "spec"
require "../../../src/miniparsers/python_http_dispatch"

describe Noir::PythonHttpDispatch do
  it "scopes reads to the correct branch of a wrapped path test" do
    body = <<-PY
      def do_POST(self):
          token = self.headers['token']
          if self.path.startswith(
              "/items/"
          ):
              item = self.path.rsplit("/", 1)[-1]
              print(json.loads(data)["value"])
          elif self.path in ("/x", "/y"):
              print(parse_qs(decoded_body).get("flag"))
      PY
    branches = Noir::PythonHttpDispatch.branches(body)
    branches.map(&.path).should eq(%w[/items/{item} /x /y])
    Noir::PythonHttpDispatch.inputs(body, "POST", branches.first, branches).should eq([{"token", "header"}, {"value", "json"}])
    Noir::PythonHttpDispatch.inputs(body, "POST", branches.last, branches).should eq([{"token", "header"}, {"flag", "form"}])
  end
end
