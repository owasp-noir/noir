require "./delimited"

@[Noir::OutputFormat(name: "tsv", description: "Tab-separated values", order: 54, structured: true)]
class OutputBuilderTsv < OutputBuilderDelimited
  protected def separator : Char
    '\t'
  end
end
