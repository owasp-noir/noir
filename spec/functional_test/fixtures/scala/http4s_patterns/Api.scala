import org.http4s.dsl.io._
import org.http4s.server.Router

object Api {
  object Term extends OptionalQueryParamDecoderMatcher[String]("term")
  object Page extends org.http4s.dsl.impl.QueryParamDecoderMatcher[Int]("""page""")

  val routes = HttpRoutes.of[IO] {
    case GET -> Root / """search""" :? Term(Some(t)) +& Page(n) => Ok()
    case req @ POST -> Root / "items" =>
      val log = "req.as[Debug]"
      req /* decode */ .as[Map[String, List[Item]]]
    case req @ POST -> Root / "form" =>
      val log = "form"
      req.decode[UrlForm] { data =>
        val values = xs.map { x => data.values.get("amount") }
        val unrelated = xs.map { data => data.values.get("shadowed") }
        Ok(values.toString)
      }
    case req @ POST -> Root / ("display") =>
      // req.as[Comment]
      val text = "req.as[Display]"
      xs.map { req => req.as[Other] }
      otherreq.as[Other]
      state.req.as[Foreign]
      Ok(text)
  }

  val labels = Map("/wrong" -> routes)
  val app = Router.apply[IO]("/api" -> routes)
}
