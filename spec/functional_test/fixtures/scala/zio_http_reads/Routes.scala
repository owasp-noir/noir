import zio.http._

object App {
  val routes = Routes(
    Method.POST / "items" -> handler { (incoming: Request) =>
      incoming.url.queryParam("""sort""")
      incoming.queryParamOrElse("page", "1")
      incoming.queryParams.get("term")
      incoming . headers . get("Accept")
      incoming.header(Header.Authorization)
      incoming.body /* decode */ .to[List[Item]]
    },
    Method.GET / "search" -> handler((req: Request) => req.url.queryParam("q")),
    Method.GET / "display" -> handler { (req: Request) =>
      val text = "Header.Authorization and req.body"
      val loc = Header.Location
      response.headers.get("response")
      other.req.body
      xs.map { req => req.queryParam("shadowed") }
      req.queryParam(s"dynamic-$name")
      filters.queryParam("foreign")
      req.bodyExtra
      Headers(Header.ContentType (value))
      Response.text(text)
    }
  )
}
