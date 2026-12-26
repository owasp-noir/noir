part of 'service.dart';
Router stale() {
  final router = Router();
  router.add('GET', '/stale', fallback);
  return router;
}
