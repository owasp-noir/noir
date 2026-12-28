package example

import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.stereotype.Component
import org.springframework.web.reactive.function.server.*

@Configuration
class RouterConfiguration {
    @Bean
    fun routes(handler: CatalogHandler) = coRouter {
        GET("/catalog", handler::find)
        POST("/catalog", handler::save)
    }
}

data class Item(val label: String)

@Component
class CatalogHandler {
    suspend fun find(req: ServerRequest): ServerResponse {
        // req.queryParam("removed")
        val input = req
        val headers = input.headers()
        val page = input.queryParams().getFirst("page")
        val region = headers.firstHeader("X-Region")
        val sid = req.cookies().getFirst("sid")
        return ServerResponse.ok().bodyValueAndAwait(listOf(page, region, sid))
    }

    suspend fun save(req: ServerRequest): ServerResponse {
        val input = req
        val item = input.awaitBody<Item>()
        return ServerResponse.ok().bodyValueAndAwait(item)
    }
}
