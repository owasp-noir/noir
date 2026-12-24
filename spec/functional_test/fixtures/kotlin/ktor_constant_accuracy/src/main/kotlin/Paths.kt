package example

object Paths {
    const val RAW = """/raw"""
    const val JOINED = "/api" + "/users"
    const val QUOTED = "/say/\"hi\""
    val DYNAMIC = "/phantom" + System.getenv("PATH_SUFFIX")
}
