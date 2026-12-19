module Noir
  # The common subset of ActiveSupport's singular rules, applied to the
  # word's tail as Rails does (`scheduled_statuses` -> `scheduled_status`).
  # Shared by the Rails analyzer (nested route keys such as `:status_id`)
  # and the auth tagger (the model CanCanCan derives from a controller
  # name), so both have to agree with Rails.
  # The irregular plural table is limited. `-ves`, `-oes`, and `-ices` are not inferred.
  module RubyInflector
    UNCOUNTABLE_TAIL = /(?:\A|_)(?:news|series|species|information|equipment|money|rice|fish|sheep|jeans|police)\z/

    SINGULAR_IRREGULARS = {
      "people" => "person", "men" => "man", "children" => "child",
      "movies" => "movie", "zombies" => "zombie",
    }

    PLURAL_IRREGULARS = {
      "person" => "people", "man" => "men", "child" => "children",
      "movie" => "movies", "zombie" => "zombies",
    }

    def self.singularize(name : String) : String
      return name if name.matches?(UNCOUNTABLE_TAIL)
      return name if name.matches?(/(?:status|bus|virus)\z/)
      SINGULAR_IRREGULARS.each { |plural, single| return name.rchop(plural) + single if name.ends_with?(plural) }
      return name.rchop("zes") if name.ends_with?("zzes")
      return name.rchop("es") if name.matches?(/(?:alias|status|bus|ss|x|ch|sh)es\z/)
      return "#{name.rchop("ies")}y" if name.matches?(/(?:[^aeiouy]|qu)ies\z/)
      return "#{name.rchop('a')}um" if name.matches?(/[ti]a\z/)
      return name.rchop('s') if name.ends_with?('s') && !name.ends_with?("ss") && name.size > 1
      name
    end

    # The regular-English subset of ActiveSupport's `pluralize`
    # (`project` -> `projects`, `policy` -> `policies`, `box` -> `boxes`).
    def self.pluralize(name : String) : String
      return name if name.matches?(UNCOUNTABLE_TAIL)
      PLURAL_IRREGULARS.each { |singular, plural| return name.rchop(singular) + plural if name.ends_with?(singular) }
      return "#{name.rchop('y')}ies" if name.matches?(/(?:[^aeiouy]|qu)y\z/)
      return "#{name}zes" if name.ends_with?("quiz")
      return "#{name}es" if name.matches?(/(?:s|x|z|ch|sh)\z/)
      "#{name}s"
    end
  end
end
