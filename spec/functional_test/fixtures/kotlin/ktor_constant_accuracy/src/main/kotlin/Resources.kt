package example

@io.ktor.resources.Resource("/typed")
data class Typed(val search: String = "")
