require "../spec_helper"
require "../../src/diff_gate"

describe Noir::DiffGate do
  it "parses a comma list case-insensitively, dropping blanks and repeats" do
    Noir::DiffGate.parse(" Added,,auth-removed,added ").should eq(["added", "auth-removed"])
    Noir::DiffGate.parse("").should be_empty
  end

  it "names the values it does not know" do
    Noir::DiffGate.unknown(["added", "removd", "changed"]).should eq(["removd"])
  end

  it "needs taggers only for the categories read off guard tags" do
    Noir::DiffGate.needs_taggers?(["added", "changed"]).should be_false
    Noir::DiffGate.needs_taggers?(["auth-removed"]).should be_true
    Noir::DiffGate.needs_taggers?(["access-widened"]).should be_true
    Noir::DiffGate.tagged(["access-widened", "added", "auth-removed"]).should eq(["access-widened", "auth-removed"])
  end

  it "recognizes breaking alone and with other categories without enabling taggers" do
    categories = Noir::DiffGate.parse("Breaking,added")
    Noir::DiffGate.unknown(categories).should be_empty
    Noir::DiffGate.needs_taggers?(categories).should be_false
    Noir::DiffGate.fired(categories, {"breaking" => 1, "added" => 0}).should eq(["breaking"])
    Noir::DiffGate.fired(["breaking"], {"breaking" => 0, "changed" => 1}).should be_empty
  end

  it "fires the requested categories that have findings" do
    counts = {"added" => 2, "removed" => 0, "changed" => 1, "auth-removed" => 0}
    Noir::DiffGate.fired(["added", "removed", "auth-removed"], counts).should eq(["added"])
    Noir::DiffGate.fired(["removed"], counts).should be_empty
  end
end
