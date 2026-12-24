object Wrapped {
  val routes = HttpRoutes.of[IO] {
    case GET ->
      Root / "health" => Ok()
  }
}
