require "./delimited"

@[Noir::OutputFormat(name: "csv", description: "Comma-separated values", order: 52, structured: true)]
class OutputBuilderCsv < OutputBuilderDelimited
  protected def separator : Char
    ','
  end
end
