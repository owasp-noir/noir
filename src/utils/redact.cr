require "yaml"

# Masks credentials in option values before they reach a log line. `-d`
# dumps every option, and debug output is what users paste into issues.
module Noir::Redact
  MASK = "***"

  # Options whose whole value is a credential.
  SECRET_KEYS = %w[ai_key]

  # `name: value` / `name=value` lists that carry credentials (probe
  # headers, header/cookie pvalue rules): the name stays visible for
  # debugging, the value is hidden. Other pvalue rules are left alone —
  # their values are printed in the endpoint output anyway.
  private NAMED_VALUE_LIST = /\A(?:probe_header|set_pvalue_(?:header|cookie))\z/

  # A URL inside free text (an option dump renders lists as `["…"]`).
  private URL_IN_TEXT = %r{[a-z][a-z0-9+.\-]*://[^\s"',\]]+}i

  # Userinfo of a URL. Greedy up to the last `@` of the authority, so a raw
  # `@` inside the password is covered too. Applied to the whole text, not
  # per `URL_IN_TEXT` match: that one stops at `'` and `,`, which a password may
  # hold (`http://admin:pa'ss@host`), and the cut-off match had no `@`.
  # It stops at `',` too: an option dump lists values as `['a', 'b']`, and
  # crossing into the next entry would mask an email's host as userinfo.
  private USERINFO = %r{(?<=://)(?:(?!',)[^/?#\s"\]])*@}

  # A query value; AI gateways take `?key=` / `?code=` credentials.
  private QUERY_VALUE = /(?<=[?&])([^=&#]*)=[^&#]*/

  # Path, query and fragment of a URL: where webhook tokens live
  # (Slack/Discord put the secret in the path).
  private URL_TAIL = %r{\A([a-z][a-z0-9+.\-]*://[^/?#]+)[/?#].+\z}i

  def self.option(key : String, value : YAML::Any) : String
    return MASK if key == "spring_config" && !value.raw.nil?
    if SECRET_KEYS.includes?(key)
      return value.to_s.empty? ? "" : MASK
    end

    if key.matches?(NAMED_VALUE_LIST) && (list = value.as_a?)
      return list.map { |entry| named_value(entry.to_s) }.to_s
    end

    key == "export_webhook" ? webhook(value.to_s) : url(value.to_s)
  end

  # Mask userinfo and query values of every URL in `text`, keeping the
  # query parameter names.
  def self.url(text : String) : String
    text.gsub(USERINFO, "#{MASK}@").gsub(URL_IN_TEXT) do |match|
      masked = match
      if query = masked.index('?')
        masked = masked[0...query] + masked[query..].gsub(QUERY_VALUE, "\\1=#{MASK}")
      end
      masked
    end
  end

  # A webhook URL down to its origin.
  def self.webhook(text : String) : String
    url(text).sub(URL_TAIL, "\\1/#{MASK}")
  end

  # Every occurrence of each secret in `text`, for text a remote party wrote
  # (a provider error body that echoes the key it was sent). Secrets under
  # four characters are left alone: masking them would garble the message
  # and hide nothing worth hiding.
  def self.secret(text : String, secrets : Enumerable(String)) : String
    secrets.reduce(text) { |acc, s| s.size < 4 ? acc : acc.gsub(s, MASK) }
  end

  # `Name: value` → `Name: ***`. Without a separator (a malformed
  # `--probe-header "Authorization Bearer xyz"`) everything after the first
  # word is hidden, and a lone word is hidden whole.
  def self.named_value(entry : String) : String
    if sep = entry.index(/[=:]/)
      "#{entry[0..sep]}#{" " if entry[sep + 1]? == ' '}#{MASK}"
    elsif space = entry.index(' ')
      "#{entry[0..space]}#{MASK}"
    else
      MASK
    end
  end
end
