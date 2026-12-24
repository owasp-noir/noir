require "spec"
require "../../../src/miniparsers/js_handler_table"

describe "JavaScript module export lines" do
  it "ignores export examples inside strings, templates, regexes and comments" do
    source = <<-TS
      const text = "export const GET = handler";
      const template = `export function POST() {}`;
      const pattern = /export const PUT =/;
      // export function DELETE() {}
      /* export const PATCH = handler; */
      TS
    Noir::JSHandlerTable.export_lines(source, "route.ts").should be_empty
  end

  it "uses exported aliases instead of local names and accepts compact braces" do
    source = <<-TS
      const GET = handler;
      const write = handler;
      export{GET as helper, write as POST};
      export { remote as PATCH } from './handlers';
      TS
    Noir::JSHandlerTable.export_lines(source, "route.ts").should eq({"helper" => 1, "POST" => 2, "PATCH" => 4})
  end

  it "finds later local declarations and keeps remote re-exports separate" do
    source = <<-TS
      export { local as GET };
      function local() { return 1; }
      const remote = () => 2;
      export { remote as POST } from './remote';
      TS
    Noir::JSHandlerTable.export_lines(source, "route.ts").should eq({"GET" => 2, "POST" => 4})
    Noir::JSHandlerTable.for(source, "route.ts").exports.keys.should eq(["GET"])
  end

  it "excludes type-only exports, default names and ambient declarations" do
    source = <<-TS
      const local = () => 1;
      export type { local as GET };
      export { type local as POST };
      export default function PUT() {}
      export declare const PATCH: () => Response;
      export interface DELETE {}
      export type OPTIONS = () => Response;
      export { local as HEAD };
      TS
    Noir::JSHandlerTable.export_lines(source, "route.ts").should eq({"HEAD" => 1})
    Noir::JSHandlerTable.for(source, "route.ts").export_names.should eq(Set{"HEAD"})
    Noir::JSHandlerTable.for(source, "route.ts").exports.keys.should eq(["HEAD"])
  end

  it "allows a runtime binding named type in an ordinary export clause" do
    source = "const type = () => 1; export { type as GET };"
    Noir::JSHandlerTable.export_lines(source, "route.ts").should eq({"GET" => 1})
    Noir::JSHandlerTable.for(source, "route.ts").exports.keys.should eq(["GET"])
  end

  it "reads every runtime binding in multiple and destructured declarations" do
    source = <<-TS
      export const meta = {}, GET = handler, POST = handler;
      export const { PUT: helper, DELETE, PATCH = handler } = handlers;
      export const [HEAD, ...OPTIONS] = handlers;
      TS
    Noir::JSHandlerTable.export_lines(source, "route.ts").should eq({
      "meta" => 1, "GET" => 1, "POST" => 1, "helper" => 2,
      "DELETE" => 2, "PATCH" => 2, "HEAD" => 3, "OPTIONS" => 3,
    })
  end

  it "attributes typed functions and re-exports to their actual statement lines" do
    source = <<-TS
      const fake = 'export const GET = ignored';
      // 앞의 주석은 소스 줄을 바꾸지 않는다.
      export async function GET(): Promise<Response> { return handler(); }
      export const POST: Handler = handler;
      export { handler as "DELETE" } from './handlers';
      TS
    Noir::JSHandlerTable.export_lines(source, "route.ts").should eq({"GET" => 3, "POST" => 4, "DELETE" => 5})
  end

  it "keeps changed content and JS/TS grammar entries separate and clears the cache" do
    first = "export const GET = handler"
    second = "export const POST = handler"
    Noir::JSHandlerTable.export_lines(first, "route.js").keys.should eq(["GET"])
    Noir::JSHandlerTable.export_lines(second, "route.js").keys.should eq(["POST"])
    Noir::JSHandlerTable.export_lines(first, "route.ts").keys.should eq(["GET"])
    Noir::ExtractionResultCache.clear_all
    Noir::JSHandlerTable.export_lines(second, "route.ts").keys.should eq(["POST"])
  end
end
