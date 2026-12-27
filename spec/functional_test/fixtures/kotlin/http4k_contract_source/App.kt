package demo

import org.http4k.contract.contract
import org.http4k.routing.bind

val app = Paths.PREFIX bind contract {
    routes += message()
}
