package library

import io.ktor.resources.Resource

@Resource("/library")
class Root(val lang: String)

class Books {
    @Resource("/detail")
    class Detail(val page: Int)
}

object Paths {
    const val PREFIX = "/v2"
}
