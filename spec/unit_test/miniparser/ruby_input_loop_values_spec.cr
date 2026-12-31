require "spec"
require "../../../src/miniparsers/ruby_request_extractor"

describe "Ruby input loop evaluation" do
  cases = [
    {"skips a while false body", "while false; params[:ghost]; end", ""},
    {"skips an until true body", "until true; cookies[:ghost]; end", ""},
    {"skips a false while modifier", "params[:ghost] while false", ""},
    {"skips a true until modifier", "cookies[:ghost] until true", ""},
    {"preserves aliases when a loop cannot start", "fields = params; while false; fields = cookies; end; fields[:page]", "query:page"},
    {"commits effects of a while condition", "while (fields = params; false); cookies[:ghost]; end; fields[:page]", "query:page"},
    {"commits effects of an until condition", "until (fields = cookies); params[:ghost]; end; fields[:sid]", "cookie:sid"},
    {"invalidates an alias changed by an unknown loop condition", "fields = params; while (fields = external); break; end; fields[:ghost]", ""},
    {"evaluates a for collection before optional iterations", "for row in (fields = params); row; end; fields[:page]", "query:page"},
    {"keeps for targets out of request bindings", "for params in rows; params[:ghost]; self.params[:page]; end", "query:page"},
    {"executes a begin while body before its false condition", "begin; fields = params; end while false; fields[:page]", "query:page"},
    {"executes a begin until body before its true condition", "begin; fields = cookies; end until true; fields[:sid]", "cookie:sid"},
    {"reads inputs used to evaluate a for assignment target", "for store[params[:key]] in rows; end", "query:key"},
    {"excludes write-only for assignment keys", "for params[:output] in rows; end; params[:page]", "query:page"},
  ]
  cases.each do |name, source, expected|
    it name do
      Noir::RubyRequestExtractor.extract_rack(source).map { |param| "#{param.type}:#{param.name}" }.sort!.should eq(expected.split)
    end
  end
end

describe "Ruby input expression values" do
  cases = [
    {"aliases the true ternary value", "fields = true ? params : cookies; fields[:page]", "query:page"},
    {"aliases the false ternary value", "fields = false ? params : cookies; fields[:sid]", "cookie:sid"},
    {"joins equal ternary collection values", "fields = flag ? params : self.params; fields[:page]", "query:page"},
    {"rejects differing ternary collection values", "fields = flag ? params : cookies; fields[:ghost]", ""},
    {"aliases a truthy disjunction left value", "fields = params || cookies; fields[:page]", "query:page"},
    {"aliases a falsey disjunction right value", "fields = nil || params; fields[:page]", "query:page"},
    {"aliases a truthy conjunction right value", "fields = params && cookies; fields[:sid]", "cookie:sid"},
    {"keeps a false conjunction from becoming a collection", "fields = false && params; fields[:ghost]", ""},
    {"returns the last parenthesized expression", "fields = (cookies[:sid]; params); fields[:page]", "cookie:sid query:page"},
    {"returns the value of a begin expression", "fields = begin; cookies[:sid]; params; end; fields[:page]", "cookie:sid query:page"},
    {"joins equal if expression values", "fields = if flag; params; else; params; end; fields[:page]", "query:page"},
    {"returns the selected unless expression value", "fields = unless false; cookies; end; fields[:sid]", "cookie:sid"},
  ]
  cases.each do |name, source, expected|
    it name do
      Noir::RubyRequestExtractor.extract_rack(source).map { |param| "#{param.type}:#{param.name}" }.sort!.should eq(expected.split)
    end
  end
end
