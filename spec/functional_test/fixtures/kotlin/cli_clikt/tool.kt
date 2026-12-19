import com.github.ajalt.clikt.core.CliktCommand
import com.github.ajalt.clikt.core.subcommands
import com.github.ajalt.clikt.parameters.arguments.argument
import com.github.ajalt.clikt.parameters.options.option

// val parser = ArgParser("comment-only")

class Tool : CliktCommand() {
    val verbose by option("-v", "--verbose")
    val config by option("--config", help = "config path (see docs)", envvar = "TOOL_CONFIG")
    override fun run() {
        val docs = """System.getenv("LITERAL_TOKEN")"""; val token = System.getenv("API_TOKEN")
    }
}

class Serve : CliktCommand() {
    val port by option("-p", "--port")
    val config by argument()
    override fun run() {
        val token = System.getenv("SERVE_TOKEN")
    }
}

fun main(args: Array<String>) = Tool().subcommands(Serve()).main(args)
