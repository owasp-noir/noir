require "spec"
require "../../../src/miniparsers/ruby_request_extractor"

describe "Ruby modifier helper declarations" do
  cases = [
    {"declares a modifier assignment before its if condition", "params = cookies if params; params[:ghost]; self.params[:page]", "query:page"},
    {"declares a modifier assignment before its unless condition", "params = cookies unless !params; params[:ghost]; self.params[:page]", "query:page"},
    {"declares a modifier assignment before its while condition", "params = cookies[:loop_ghost] while params; self.params[:page]", "query:page"},
    {"declares a modifier assignment before its until condition", "params = cookies[:loop_ghost] until !params; self.params[:page]", "query:page"},
    {"keeps an initialized helper local through a modifier declaration", "params = cookies; params = headers if params; params['Accept']", "header:Accept"},
  ]
  cases.each do |name, source, expected|
    it name do
      Noir::RubyRequestExtractor.extract_rack(source).map { |param| "#{param.type}:#{param.name}" }.sort!.should eq(expected.split)
    end
  end
end
