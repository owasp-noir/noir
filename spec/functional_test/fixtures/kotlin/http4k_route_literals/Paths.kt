package example

object Paths {
    val DYNAMIC = "/dynamic" + System.getenv("SUFFIX")
    val TRANSFORMED = "/TRANSFORMED"
        .lowercase()
    object Version { const val BASE = "/v2" }
    const val USERS = Version.BASE +
        "/users"
    const val RAW = """/raw"""
    const val QUOTED = "/say/\"yes\""
}
