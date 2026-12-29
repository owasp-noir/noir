import org.scalatra._

class Servlet extends ScalatraServlet {
  get("/search/:id") {
    val id = params.get("id")
    val term = params.get("term")
    val lang = params.getOrElse("lang", "en")
    val tags = multiParams.get("tags")
    val theme = cookies("theme")
    val locale = cookies.getOrElse("locale", "en")
    val accept = request /* proxy */ .getHeaders("Accept")
    s"${params("""café""")} ${this.params("page")}"
  }

  post("/items") {
    parsedBody /* decoder */ .extract[List[Item]]
  }

  post("/raw")(params("body") + request.body)

  get("/display") {
    val sample = "request.body"
    params(s"dynamic-$name")
    other.params("other")
    other.cookies.get("foreign")
    other.request.getHeader("unrelated")
    myparams("noise")
    request.bodyOptionExtra
    sample
  }
}

object Cache {
  val cached = get("/lookup")
}
