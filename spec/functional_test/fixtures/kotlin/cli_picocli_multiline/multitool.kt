import picocli.CommandLine
import picocli.CommandLine.Command
import picocli.CommandLine.Option
import picocli.CommandLine.Parameters
import java.util.concurrent.Callable

@Command(name = "multitool", subcommands = [ServeCommand::class, DeployCommand::class])
class MultiTool : Callable<Int> {
    override fun call(): Int = 0
}

// Wrapped command annotation, plus annotation-and-property on the same line.
@Command(
    description = ["description with an unmatched closing parenthesis )"],
    name = "serve"
)
class ServeCommand : Callable<Int> {
    @Option(names = ["-p", "--port"]) var port: Int = 8080
    @Parameters(index = "0") lateinit var target: String
    override fun call(): Int = 0
}

@Command(
    description = [
        "deploy line one",
        "deploy line two",
        "deploy line three",
        "deploy line four",
        "deploy line five",
        "deploy line six",
        "deploy line seven",
        "deploy line eight",
        "deploy line nine",
        "deploy line ten",
    ],
    name = "deploy"
)
class DeployCommand : Callable<Int> {
    override fun call(): Int = 0
}

fun main(args: Array<String>) {
    CommandLine(MultiTool()).execute(*args)
}
