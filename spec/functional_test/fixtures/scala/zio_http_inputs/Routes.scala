import zio.http._
import zio.http.codec._
import zio.http.endpoint._

object Routes {
  val list = Endpoint(Method.GET / "items")
    .query(HttpCodec.query[String]("filter").optional)
    .header[String]("X-Client")
    .outCodec(HttpCodec.header("X-Result"))
    .example(example.query("sample"))

  val combined = (Endpoint(Method.POST / "items" / PathCodec.int("id")))
    .inCodec(HttpCodec.query[String]("order") ++ HttpCodec.header("X-Trace"))
    .outError(HttpCodec.header("X-Error"))

  val display = Endpoint(Method.GET / "display")
    .query(client.query("foreign"))
    .header[String](s"X-$name")
    .implement { value => response.header("out") }

  val page = zio.http.Method.GET / "pages" / int("n").transform(identity)(identity) ->
    handler { (n: Int, input: zio.http.Request) =>
      val limit = (input.url).queryParamTo[Int]("limit")
      val keys = input.queryParamsTo[Int]("keys")
      val version = input.header(Header.ETag)
      Response.ok
    }.map { req => req.body }

  val inspect = Method.TRACE / "inspect" ->
    handler { (input) => input.header(zio.http.Header.WWWAuthenticate) }

  val noRequest = Method.GET / "status" ->
    handler { (req: Response) => req.headers.get("output") }

  // Do not emit partial paths for unresolved declarations.
  val computed = Method.GET / "unresolved" / dynamic -> handler(Response.ok)
  val unrelated = Method.GET / "foreign" / other.int("otherId") -> handler(Response.ok)
}
