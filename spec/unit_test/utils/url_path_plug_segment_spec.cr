require "../../spec_helper"
require "../../../src/utils/url_path"

private def plug_names(path : String) : Array(String)
  Noir::URLPath.names(path, Noir::URLPath::PLUG_SEGMENT_PARAM)
end

describe "Noir::URLPath::PLUG_SEGMENT_PARAM" do
  it "reads a param after a literal prefix in its segment" do
    plug_names("/api/v:version/pages/:id").should eq(["version", "id"])
    plug_names("/fam/pre-:slug/a").should eq(["slug"])
    plug_names("/fam/item_:sku").should eq(["sku"])
    plug_names("/x:one/y:two").should eq(["one", "two"])
  end

  it "reads a glob after a literal prefix only at the end of the path" do
    plug_names("/glob/pre*rest").should eq(["rest"])
    plug_names("/files/*path").should eq(["path"])
    plug_names("/glob/pre*rest/more").should be_empty
  end

  it "leaves segments the Plug grammar rejects unread" do
    plug_names("/doc/:name.json").should be_empty
    plug_names("/a:b:c").should be_empty
    plug_names("/jobs{/*path}").should be_empty
    plug_names("/v1/things:batch-get").should be_empty
  end
end
