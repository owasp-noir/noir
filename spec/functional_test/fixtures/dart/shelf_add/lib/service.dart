import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
part 'service.g.dart';

class Service {
  Router get router => _build(this);
}

Response fallback(Request request) => Response.notFound("missing");

Router api(String method, String suffix) {
  final routes = Router()
    ..add('post', '/items', (Request request) => Response.ok(request.url.queryParameters['filter']))
    ..add(method, '/dynamic', fallback)
    ..add('GET', '/items/' + suffix, fallback);
  return routes;
}
