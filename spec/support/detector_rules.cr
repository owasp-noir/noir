# Exercise the production registry against the original, untrimmed examples.
module DetectorRuleFixtures
  SOURCES = {{ run("../../src/tagger/rules/embed.cr", __DIR__ + "/../../src/detector/rules") }}
end
