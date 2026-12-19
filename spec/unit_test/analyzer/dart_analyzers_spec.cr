require "file_utils"
require "../../spec_helper"
require "../../../src/models/code_locator"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/dart/alfred"
require "../../../src/analyzer/analyzers/dart/angel3"
require "../../../src/analyzer/analyzers/dart/cli"
require "../../../src/analyzer/analyzers/dart/get_server"
require "../../../src/analyzer/analyzers/dart/http"
require "../../../src/analyzer/analyzers/dart/serverpod"
require "../../../src/analyzer/analyzers/dart/shelf"
require "../../../src/analyzer/analyzers/dart/dart_frog"

private def scan_dart(files : Hash(String, String), callees : Bool = false, analyzer : Analyzer.class = Analyzer::Dart::Shelf) : Tuple(Array(Endpoint), Time::Span)
  temp_dir = File.tempname("dart_analyzers")
  CodeLocator.instance.clear_all
  files.each do |relative, content|
    path = File.join(temp_dir, relative)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, content)
    CodeLocator.instance.register_file(path, content)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
  options["include_callee"] = YAML::Any.new(true) if callees
  endpoints = [] of Endpoint
  elapsed = Time.measure { endpoints = analyzer.new(options).analyze }
  {endpoints, elapsed}
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(temp_dir) if temp_dir
end

describe Analyzer::Dart::Shelf do
  it "ignores router calls inside multiline strings" do
    source = <<-DART
      import 'package:shelf_router/shelf_router.dart';
      final router = Router();
      final docs = '''
        router.get('/fake', (request) => Response.ok('example'));
      ''';
      router.get('/real', (request) => Response.ok('ready'));
      DART

    endpoints, _ = scan_dart({"bin/server.dart" => source}, analyzer: Analyzer::Dart::Shelf)
    endpoints.map(&.url).should eq(["/real"])
  end

  # Every route used to pay O(offset) char<->byte seeks (`String#[]`,
  # `MatchData#end`, `char_index_to_byte_index`) once the file held one
  # multi-byte char, so a many-route non-ASCII file was quadratic.
  it "scans a many-route non-ASCII file about as fast as an ASCII one" do
    build = ->(comment : String) do
      String.build do |io|
        io << "import 'package:shelf_router/shelf_router.dart';\nfinal r = Router()\n"
        3000.times { |i| io << "  // #{comment}\n  ..get('/p#{i}/<id>', (req, id) => Response.ok('#{comment}'))\n" }
        io << ";\n"
      end
    end

    ascii, ascii_time = scan_dart({"bin/server.dart" => build.call("plain ascii route comment text")})
    cjk, cjk_time = scan_dart({"bin/server.dart" => build.call("한국어 주석 라우트 설명입니다 ✓ 日本語")})

    ascii.size.should eq(3000)
    cjk.map(&.url).should eq(ascii.map(&.url))
    cjk_time.should be < ascii_time * 4 + 1.second
  end

  # An arrow handler's body ran to the next `;`, which in a `..get(...)`
  # cascade is the end of the whole chain: every route rescanned the rest.
  it "bounds a cascade arrow handler's callee body at its route call" do
    source = String.build do |io|
      io << "import 'package:shelf_router/shelf_router.dart';\nfinal r = Router()\n"
      1000.times { |i| io << "  ..get('/p#{i}', (req) => Response.ok(render#{i}()))\n" }
      io << ";\n"
    end

    plain, plain_time = scan_dart({"bin/server.dart" => source})
    with_callees, callee_time = scan_dart({"bin/server.dart" => source}, callees: true)

    with_callees.map(&.url).should eq(plain.map(&.url))
    with_callees.find! { |e| e.url == "/p0" }.callees.map(&.name).sort!.should eq(["Response.ok", "render0"])
    callee_time.should be < plain_time * 4 + 1.second
  end

  it "reads query, header and body inputs from inline and referenced handlers" do
    source = <<-DART
      import 'package:shelf_router/shelf_router.dart';

      final _router = Router()
        ..get('/echo/<message>', _echoHandler)
        ..post('/messages', (Request request) async {
          final payload = jsonDecode(await request.readAsString());
          return Response.ok(payload['text']);
        })
        ..put('/raw', (Request request) async => Response.ok(await request.readAsString()));

      Response _echoHandler(Request request) {
        // request.headers['commented-out']
        final lang = request.url.queryParameters['lang'];
        final token = request.headers['x-api-key'];
        return Response.ok('$lang $token');
      }
      DART
    endpoints, _ = scan_dart({"bin/server.dart" => source})
    params = ->(url : String) { endpoints.find! { |e| e.url == url }.params.map { |p| {p.name, p.param_type} } }

    params.call("/echo/{message}").should eq([{"message", "path"}, {"lang", "query"}, {"x-api-key", "header"}])
    params.call("/messages").should eq([{"text", "json"}])
    params.call("/raw").should eq([{"body", "json"}])
  end

  it "keeps trailing middleware arguments outside the handler body" do
    source = <<-DART
      import 'package:shelf_router/shelf_router.dart';
      final router = Router()
        ..post('/messages', (Request request) async =>
          Response.ok(await request.readAsString()),
          middleware: [auditMiddleware]);
      DART

    endpoints, _ = scan_dart({"bin/server.dart" => source}, callees: true, analyzer: Analyzer::Dart::Shelf)
    post = endpoints.find! { |endpoint| endpoint.url == "/messages" }
    post.params.map { |param| {param.name, param.param_type} }.should eq([{"body", "json"}])
    post.callees.map(&.name).sort!.should eq(["Response.ok", "request.readAsString"])
  end
end

describe Analyzer::Dart::GetServer do
  it "ignores GetPage and path constants in multiline string examples" do
    source = <<-DART
      final docs = '''
        const String HOME = '/fake';
        GetPage(name: HOME, page: () => FakePage());
      ''';
      const String HOME = '/real';
      final pages = [GetPage(name: HOME, page: () => RealPage())];
      DART

    endpoints, _ = scan_dart({"lib/routes.dart" => source}, analyzer: Analyzer::Dart::GetServer)
    endpoints.map(&.url).uniq!.should eq(["/real"])
  end

  it "resolves path constant chains beyond five references" do
    source = String.build do |io|
      io << "const String PATH0 = '/v0';\n"
      1.upto(8) { |index| io << "const String PATH#{index} = '$PATH#{index - 1}/#{index}';\n" }
      io << "final pages = [GetPage(name: PATH8, page: () => Page())];\n"
    end

    endpoints, _ = scan_dart({"lib/routes.dart" => source}, analyzer: Analyzer::Dart::GetServer)
    endpoints.map(&.url).uniq!.should eq(["/v0/1/2/3/4/5/6/7/8"])
  end

  it "resolves same-named constants by their declaring class" do
    source = <<-DART
      class UserRoutes {
        static const String HOME = '/users';
      }
      class AdminRoutes {
        static const String HOME = '/admin';
      }
      final pages = [
        GetPage(name: UserRoutes.HOME, page: () => UserPage()),
        GetPage(name: AdminRoutes.HOME, page: () => AdminPage()),
      ];
      DART

    endpoints, _ = scan_dart({"lib/routes.dart" => source}, analyzer: Analyzer::Dart::GetServer)
    endpoints.map(&.url).uniq!.should eq(["/users", "/admin"])
  end

  it "does not fall back from an unknown qualified constant to a bare name" do
    source = <<-DART
      class UserRoutes {
        static const String HOME = '/users';
      }
      final pages = [
        GetPage(name: MissingRoutes.HOME, page: () => MissingPage()),
        GetPage(name: UserRoutes.HOME, page: () => UserPage()),
      ];
      DART

    endpoints, _ = scan_dart({"lib/routes.dart" => source}, analyzer: Analyzer::Dart::GetServer)
    endpoints.map(&.url).uniq!.should eq(["/users"])
  end
end

describe Analyzer::Dart::Http do
  it "ignores dart:io route patterns inside string literals" do
    source = <<-DART
      import 'dart:io';
      Future<void> main() async {
        final server = await HttpServer.bind('127.0.0.1', 8080);
        final example = "request.uri.path == '/fake'; request.method == 'POST';";
        await for (final request in server) {
          if (request.uri.path == '/real' && request.method == 'GET') {
            request.response.close();
          }
        }
      }
      DART

    endpoints, _ = scan_dart({"bin/server.dart" => source}, analyzer: Analyzer::Dart::Http)
    endpoints.map { |endpoint| {endpoint.url, endpoint.method} }.should eq([{"/real", "GET"}])
  end
end

describe Analyzer::Dart::Serverpod do
  it "ignores endpoint class examples inside multiline strings" do
    source = <<-DART
      final docs = '''
        class FakeEndpoint extends Endpoint {
          Future<void> fake(Session session) async {}
        }
      ''';
      class RealEndpoint extends Endpoint {
        Future<void> ping(Session session) async {}
      }
      DART

    endpoints, _ = scan_dart({"lib/src/endpoints/example.dart" => source}, analyzer: Analyzer::Dart::Serverpod)
    endpoints.map(&.url).should eq(["/real/ping"])
  end

  it "resolves const route instances registered with addRoute" do
    source = <<-DART
      class HealthRoute extends Route {}
      void configure(Serverpod pod) {
        pod.webServer.addRoute(const HealthRoute(), '/health');
      }
      DART

    endpoints, _ = scan_dart({"lib/server.dart" => source}, analyzer: Analyzer::Dart::Serverpod)
    endpoints.map(&.url).should eq(["/health"])
  end

  it "defaults web routes to GET only when method configuration is omitted" do
    source = <<-DART
      class DefaultRoute extends Route {}
      class EmptyMethodsRoute extends Route {
        EmptyMethodsRoute() : super(methods: {});
      }
      void configure(Serverpod pod) {
        pod.webServer.addRoute(DefaultRoute(), '/default');
        pod.webServer.addRoute(EmptyMethodsRoute(), '/disabled');
      }
      DART

    endpoints, _ = scan_dart({"lib/server.dart" => source}, analyzer: Analyzer::Dart::Serverpod)
    endpoints.map { |endpoint| {endpoint.url, endpoint.method} }.should eq([{"/default", "GET"}])
  end
end

describe Analyzer::Dart::Serverpod do
  it "parses optional RPC parameters with commas in default values" do
    source = <<-DART
      class SearchEndpoint extends Endpoint {
        Future<void> search(Session session, [String /* label */ label = 'a,b', int page = 1]) async {}
        Future<void> update(Session session, {required String token, Map<String, String> filters = const {'term': 'a,b'}}) async {}
      }
      DART

    endpoints, _ = scan_dart({"lib/src/endpoints/search_endpoint.dart" => source}, analyzer: Analyzer::Dart::Serverpod)
    params = ->(method : String) { endpoints.find! { |endpoint| endpoint.url == "/search/#{method}" }.params.map { |param| {param.name, param.value, param.param_type} } }
    params.call("search").should eq([{"label", "String", "json"}, {"page", "int", "json"}])
    params.call("update").should eq([{"token", "String", "json"}, {"filters", "Map<String, String>", "json"}])
  end
end

describe Analyzer::Dart::Cli do
  it "ignores command options and arguments inside string examples" do
    source = <<-DART
      import 'package:args/args.dart';
      final docs = '''
        parser.addOption('fake');
        args[3];
        Platform.environment['FAKE'];
      ''';
      void main(List<String> args) {
        final parser = ArgParser();
        parser.addOption('real');
        print(args[0]);
      }
      DART

    endpoints, _ = scan_dart({"bin/server.dart" => source}, analyzer: Analyzer::Dart::Cli)
    endpoints.size.should eq(1)
    endpoints.first.params.map { |param| {param.name, param.param_type} }.should eq([{"real", "flag"}, {"arg0", "argument"}])
  end
end

describe Analyzer::Dart::Alfred do
  it "ignores router bindings and calls inside multiline strings" do
    source = <<-DART
      import 'package:alfred/alfred.dart';
      final app = Alfred();
      final docs = '''
        final fake = Alfred();
        app.get('/fake', (req, res) => 'example');
      ''';
      app.get('/real', (req, res) => 'ready');
      DART

    endpoints, _ = scan_dart({"bin/server.dart" => source}, analyzer: Analyzer::Dart::Alfred)
    endpoints.map(&.url).should eq(["/real"])
  end

  it "resolves deeply chained route prefixes when declarations are forward" do
    source = <<-DART
      import 'package:alfred/alfred.dart';
      final app = Alfred();
      final fourth = third.route('/fourth');
      final third = second.route('/third');
      final second = first.route('/second');
      final first = app.route('/first');
      fourth.get('/leaf', (req, res) => 'ready');
      DART

    endpoints, _ = scan_dart({"bin/server.dart" => source}, analyzer: Analyzer::Dart::Alfred)
    endpoints.map(&.url).should eq(["/first/second/third/fourth/leaf"])
  end

  it "scans route calls from many router variables in one pass" do
    source = String.build do |io|
      io << "import 'package:alfred/alfred.dart';\n"
      80.times do |index|
        io << "final app#{index} = Alfred();\n"
        io << "app#{index}.get('/route#{index}', (req, res) => 'ok');\n"
      end
      io << "final cache = <String, String>{};\ncache.get('unrelated');\n"
    end

    endpoints, _ = scan_dart({"bin/server.dart" => source}, analyzer: Analyzer::Dart::Alfred)
    endpoints.size.should eq(80)
    endpoints.map(&.url).sort!.should eq((0...80).map { |index| "/route#{index}" }.sort!)
  end
end

describe Analyzer::Dart::Angel3 do
  it "ignores router bindings and calls inside multiline strings" do
    source = <<-DART
      import 'package:angel3_framework/angel3_framework.dart';
      final app = Angel();
      final docs = '''
        final fake = Angel();
        app.get('/fake', (req, res) => 'example');
        fake.post('/also-fake', (req, res) => 'example');
      ''';
      app.get('/real', (req, res) => 'ready');
      DART

    endpoints, _ = scan_dart({"bin/server.dart" => source}, analyzer: Analyzer::Dart::Angel3)
    endpoints.map(&.url).should eq(["/real"])
  end

  it "recognizes explicitly typed group router parameters" do
    source = <<-DART
      import 'package:angel3_framework/angel3_framework.dart';
      final app = Angel();
      app.group('/api', (Router router) {
        router.get('/items', (req, res) => 'ok');
      });
      DART

    endpoints, _ = scan_dart({"bin/server.dart" => source}, analyzer: Analyzer::Dart::Angel3)
    endpoints.map(&.url).should eq(["/api/items"])
  end
end

describe Analyzer::Dart::DartFrog do
  it "scopes assigned onRequest handlers separately from helper functions" do
    source = <<-DART
      final onRequest = (RequestContext context) async => Response.json(
        body: {'q': context.request.uri.queryParameters['q']},
      );
      Future<Response> helper(RequestContext context) async {
        final method = HttpMethod.delete;
        context.request.json();
        return Response(statusCode: 500);
      }
      DART

    endpoints, _ = scan_dart({"routes/search.dart" => source}, analyzer: Analyzer::Dart::DartFrog)
    endpoints.map(&.method).should eq(["GET", "POST", "PUT", "DELETE", "PATCH"])
    endpoints.each do |endpoint|
      endpoint.params.map { |param| {param.name, param.param_type} }.should eq([{"q", "query"}])
    end
  end

  it "limits methods and request inputs to the onRequest handler" do
    source = <<-DART
      import 'package:dart_frog/dart_frog.dart';

      Future<Response> onRequest(RequestContext context) async {
        final lang = context.request.uri.queryParameters['lang'];
        return Response.json(body: {'lang': lang});
      }

      Future<Response> helper(RequestContext context) async {
        context.request.uri.queryParameters['helper'];
        context.request.json();
        final other = HttpMethod.delete;
        return Response(statusCode: 500);
      }
      DART
    endpoints, _ = scan_dart({"routes/index.dart" => source}, analyzer: Analyzer::Dart::DartFrog)

    endpoints.map(&.method).should eq(["GET", "POST", "PUT", "DELETE", "PATCH"])
    endpoints.each do |endpoint|
      endpoint.params.map { |param| {param.name, param.param_type} }.should eq([{"lang", "query"}])
    end
  end

  it "ignores a handler and websocket examples inside string literals" do
    source = <<-DART
      final docs = '''
        Future<Response> onRequest(RequestContext context) async => webSocketHandler(fake);
        HttpMethod.delete;
      ''';
      DART
    endpoints, _ = scan_dart({"routes/docs.dart" => source}, analyzer: Analyzer::Dart::DartFrog)
    endpoints.should be_empty
  end

  it "does not let a websocket example override a normal request handler" do
    source = <<-DART
      final docs = 'webSocketHandler(handler)';
      Future<Response> onRequest(RequestContext context) async => Response.ok('ready');
      DART
    endpoints, _ = scan_dart({"routes/status.dart" => source}, analyzer: Analyzer::Dart::DartFrog)

    endpoints.map(&.method).should eq(["GET", "POST", "PUT", "DELETE", "PATCH"])
    endpoints.each(&.protocol.should(eq("http")))
  end

  it "reads query, header and body inputs from the onRequest file" do
    source = <<-DART
      import 'package:dart_frog/dart_frog.dart';

      Future<Response> onRequest(RequestContext context) async {
        return switch (context.request.method) {
          HttpMethod.get => _get(context),
          HttpMethod.post => _post(context),
          _ => Future.value(Response(statusCode: 405)),
        };
      }

      Future<Response> _get(RequestContext context) async {
        final params = context.request.uri.queryParameters;
        final auth = context.request.headers['Authorization'];
        return Response.json(body: {'limit': params['limit']});
      }

      Future<Response> _post(RequestContext context) async {
        final body = await context.request.json() as Map<String, dynamic>;
        return Response.json(body: {'name': body['name']});
      }
      DART
    endpoints, _ = scan_dart({"routes/users/index.dart" => source}, analyzer: Analyzer::Dart::DartFrog)
    params = ->(verb : String) { endpoints.find! { |e| e.method == verb }.params.map { |p| {p.name, p.param_type} } }

    params.call("GET").should eq([{"Authorization", "header"}, {"limit", "query"}])
    params.call("POST").should eq([{"name", "json"}])
  end

  it "ignores method switch cases inside multiline strings" do
    source = <<-DART
      Future<Response> onRequest(RequestContext context) async {
        switch (context.request.method) {
          case HttpMethod.get:
            return _get(context);
          case HttpMethod.post:
            final docs = '''
              case HttpMethod.get:
                return _fake(context);
            ''';
            return _post(context);
          default:
            return Response(statusCode: 405);
        }
      }
      Future<Response> _get(RequestContext context) async {
        final page = context.request.uri.queryParameters['page'];
        return Response.json(body: {'page': page});
      }
      Future<Response> _post(RequestContext context) async => Response.ok('ok');
      DART

    endpoints, _ = scan_dart({"routes/search.dart" => source}, analyzer: Analyzer::Dart::DartFrog)
    params = ->(verb : String) { endpoints.find! { |endpoint| endpoint.method == verb }.params.map { |param| {param.name, param.param_type} } }
    endpoints.map(&.method).sort!.should eq(["GET", "POST"])
    params.call("GET").should eq([{"page", "query"}])
    params.call("POST").should be_empty
  end

  it "keeps request inputs on the verb-specific Dart Frog handler" do
    source = <<-DART
      import 'package:dart_frog/dart_frog.dart';

      Future<Response> onRequest(RequestContext context, String id) async {
        print(context.request.uri.queryParameters['locale']);
        switch (context.request.method) {
          case HttpMethod.get:
            if (id.isNotEmpty) {
              context.toString();
            }
            return _get(context);
          case HttpMethod.put:
            return _put(context);
          case HttpMethod.delete:
            return _delete(context, id);
          case HttpMethod.head:
          case HttpMethod.options:
          case HttpMethod.patch:
          case HttpMethod.post:
            return Response(statusCode: 405);
        }
      }

      Future<Response> _get(RequestContext context) async {
        final page = context.request.uri.queryParameters['page'];
        return Response.json(body: {'page': page});
      }

      Future<Response> _put(RequestContext context) async {
        final body = await context.request.json() as Map<String, dynamic>;
        return Response.json(body: body);
      }

      Future<Response> _delete(RequestContext context, String id) async {
        return Response(statusCode: 204);
      }
      DART
    endpoints, _ = scan_dart({"routes/todos/[id].dart" => source}, analyzer: Analyzer::Dart::DartFrog)
    params = ->(verb : String) { endpoints.find! { |endpoint| endpoint.method == verb }.params.map { |param| {param.name, param.param_type} } }

    endpoints.map(&.method).sort!.should eq(["DELETE", "GET", "PUT"])
    params.call("GET").should eq([{"id", "path"}, {"page", "query"}, {"locale", "query"}])
    params.call("PUT").should eq([{"id", "path"}, {"body", "json"}, {"locale", "query"}])
    params.call("DELETE").should eq([{"id", "path"}, {"locale", "query"}])
  end
end
