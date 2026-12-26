package example

import cats.effect._
import org.http4s._
import org.http4s.dsl.io._

object FormRoutes {
  def forms(other: Request[IO], defaults: UrlForm, formsList: List[UrlForm]) = HttpRoutes.of[IO] {
    case req @ POST -> Root / "calculate" =>
      req
        .decode[UrlForm] { data =>
          val sample = defaults.values.get("unrelated")
          val keys = formsList.map { data => data.values.get("shadowed") }
          Ok(data.values.get("amount").toString)
        }
    case req @ POST -> Root / "other" =>
      other.decode[UrlForm] { data => Ok(data.values.get("notRequest").toString) }
  }
}
