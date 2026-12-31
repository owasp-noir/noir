import io.micronaut.http.annotation.*

@Controller(/* base */ "/api")
class Api {
    @Get(/* path */ "/live")
    fun read(@QueryValue(/* key */ "page") value: String) = value
}
