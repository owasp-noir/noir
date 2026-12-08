require "../../../models/detector"
require "../../../models/code_locator"

module Detector::Specification
  class ApacheHttpd < Detector
    # Registers each Apache config path in `CodeLocator`.
    # Memo safety: `applicable?` consults the path
    # (/nginx/ path exclusion), not just the basename.
    detector_for "apache_httpd", idempotent: false, path_sensitive: true

    HTACCESS          = ".htaccess"
    APACHE_DIRECTIVES = [
      "<VirtualHost",
      "<Location",
      "<LocationMatch",
      "<Directory",
      "RewriteRule",
      "Alias",
      "ScriptAlias",
      "ProxyPass",
      "ProxyPassMatch",
      "Redirect",
      "RedirectMatch",
    ]
    APACHE_HINT_RE = /(?:VirtualHost|Location|LocationMatch|Directory|RewriteRule|Alias|ScriptAlias|ProxyPass|ProxyPassMatch|Redirect|RedirectMatch)/i
    ALIAS_LINE_RE  = /\Aalias[ \t]+(?:"\/[^"]*"|\/\S*)[ \t]+\S/i
    REDIRECT_RE    = /\Aredirect[ \t]+(?:(?:permanent|temp|seeother|gone|[34]\d\d)[ \t]+)?(?:"\/[^"]*"|\/\S*)(?:[ \t]+\S|[ \t]*\z)/i

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)
      return false unless apache_shape?(file_contents)

      CodeLocator.instance.push(Noir::LocatorKeys::APACHE_HTTPD_SPEC, filename)
      true
    end

    def applicable?(filename : String) : Bool
      base = File.basename(filename)
      return true if base == HTACCESS
      apache_conf?(filename) && !nginx_only?(filename)
    end

    # Avoid claiming nginx-only fragments by name to prevent the
    # detector from registering files that obviously belong to the
    # other server. The content guard below is the authoritative
    # check; this is just a fast skip for paths that scream nginx.
    private def nginx_only?(filename : String) : Bool
      lower = base_relative_path(filename).downcase
      lower.includes?("/nginx/") || lower.starts_with?("nginx/") || File.basename(lower) == "nginx.conf"
    end

    private def apache_conf?(filename : String) : Bool
      lower = filename.downcase
      lower.ends_with?(".conf") || lower.ends_with?(".conf.in") || lower.ends_with?(".conf.template")
    end

    private def apache_shape?(content : String) : Bool
      return false unless content.matches?(APACHE_HINT_RE)

      content.each_line do |raw|
        line = raw.lstrip
        next if line.empty? || line.starts_with?('#')
        return true if APACHE_DIRECTIVES.any? { |directive| apache_directive?(line, directive) }
      end

      false
    end

    private def apache_directive?(line : String, directive : String) : Bool
      return false unless ApacheHttpd.ascii_prefix?(line, directive)
      return true if directive.starts_with?('<')

      end_index = directive.size
      return true if end_index >= line.size
      return false unless line[end_index].whitespace?

      stripped = line.rstrip
      case directive
      when "Alias"
        !stripped.ends_with?(';') && stripped.matches?(ALIAS_LINE_RE)
      when "Redirect"
        !stripped.ends_with?(';') && stripped.matches?(REDIRECT_RE)
      else
        true
      end
    end

    # Shared with `Analyzer::Specification::ApacheHttpd`.
    def self.ascii_prefix?(value : String, prefix : String) : Bool
      return false if value.size < prefix.size

      prefix.each_byte.each_with_index do |byte, idx|
        return false unless ascii_downcase(value.byte_at(idx)) == ascii_downcase(byte)
      end

      true
    end

    private def self.ascii_downcase(byte : UInt8) : UInt8
      if byte >= 65 && byte <= 90
        byte + 32
      else
        byte
      end
    end
  end
end
