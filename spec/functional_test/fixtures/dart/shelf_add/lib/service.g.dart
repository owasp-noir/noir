// Generated companion
part of 'service.dart';

Router _build(Service service) {
  final router = Router();
  router.add(
    'GET',
    r'/items/<id>',
    (Request request, String id) => Response.ok(request.headers['x-key']),
  );
  return router;
}
