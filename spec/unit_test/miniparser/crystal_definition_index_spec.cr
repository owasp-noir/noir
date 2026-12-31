require "spec"
require "../../../src/miniparsers/crystal_definition_index"

describe "Crystal accuracy regressions" do
  it "owns methods by namespace across nested block boundaries" do
    source = Noir::CrystalSourceIndex.new(<<-SOURCE)
      module API
        class Users
          def show
            if allowed
              render()
            end
          end
          def create
            save()
          end
        end
      end
      SOURCE
    entries = Noir::CrystalDefinitionIndex.new(source).entries
    entries.map { |e| {e.namespace, e.name} }.should eq [{"API::Users", "show"}, {"API::Users", "create"}]
    source.body(entries[1].index).not_nil![0].should contain("save()")
  end
end

describe "Crystal accuracy regressions" do
  it "recognizes tab-separated Crystal namespace declarations" do
    source = Noir::CrystalSourceIndex.new("module\tAPI\nclass\tUsers\ndef show\n render()\nend\nend\nend")
    Noir::CrystalDefinitionIndex.new(source).entries.map { |entry| {entry.namespace, entry.name} }.should eq [{"API::Users", "show"}]
  end
end
