import picocli.CommandLine
import picocli.CommandLine.Command
import picocli.CommandLine.Option
import picocli.CommandLine.Parameters
import java.util.concurrent.Callable

@Command(name = "tool")
class Tool : Callable<Int> {
    override fun call(): Int = 0
}

@Command(name = "serve")
class Serve : Callable<Int> {
    @Option(
        names = ["-p", "--port"],
        description = ["Example text: var phantom: String"]
    )
    var port: Int = 8080

    @Parameters(
        index = "0",
        description = ["config file"]
    )
    lateinit var config: String

    override fun call(): Int = 0
}

fun main(args: Array<String>) = CommandLine(Tool()).execute(*args)
