module Analyzer::Perl
  # Shared helpers for the Perl framework analyzers (Catalyst, Mojolicious,
  # Dancer2). Kept framework-agnostic so each analyzer can opt in without
  # duplicating string conventions.
  module Helper
    extend self

    # An unqualified param is method-dependent. Keep that decision until
    # fan-out so an "any" handler only needs to be parsed once.
    record Input, name : String, source : String? = nil do
      def param(method : String) : Param
        kind = source || (method.in?("GET", "HEAD", "OPTIONS") ? "query" : "form")
        Param.new(name, "", kind)
      end
    end

    # Consume the whole key so a computed expression cannot become a
    # truncated parameter. Quoted keys can contain dots or brackets.
    HASH_KEY = /\{\s*(?:'([^']+)'|"([^"\$@]+)"|([A-Za-z_]\w*))\s*\}/

    def underscore(name : String) : String
      name.gsub(/([a-z0-9])([A-Z])/, "\\1_\\2").downcase
    end
  end
end
