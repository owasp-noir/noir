object Wrapped {
  val routes = path(
    "health"
  ) { get { complete("ok") } }
}
