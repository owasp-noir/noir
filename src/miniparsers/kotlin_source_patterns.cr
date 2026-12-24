# Cheap lexical gates shared by Kotlin engines and AST extractors.
module Noir::KotlinSourcePatterns
  KTOR_RESOURCE_ANNOTATION_RE = /@\s*(?:io\s*\.\s*ktor\s*\.\s*resources\s*\.\s*)?Resource\b/

  def self.ktor_resource_annotation?(source : String) : Bool
    source.includes?('@') && source.matches?(KTOR_RESOURCE_ANNOTATION_RE)
  end
end
