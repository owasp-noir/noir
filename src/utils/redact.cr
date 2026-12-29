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
  private NAMED_VALUE_LISTS = %w[probe_header set_pvalue_header set_pvalue_cookie]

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
  private QUERY_VALUE = /(?<=[?&])[^=&#]*=([^&#]*)/

  # Path, query and fragment of a URL: where webhook tokens live
  # (Slack/Discord put the secret in the path).
  private URL_TAIL = %r{\A([a-z][a-z0-9+.\-]*://[^/?#]+)[/?#].+\z}i

  def self.option(key : String, value : YAML::Any) : String
    return MASK if key == "spring_config" && !value.raw.nil?

    named = NAMED_VALUE_LISTS.includes?(key)
    if named && (list = value.as_a?)
      return String.build do |io|
        io << '['
        list.join(io, ", ") do |entry, output|
          masked = entry.as_s?.try { |text| named_value(text) } || MASK
          masked.inspect(output)
        end
        io << ']'
      end
    end

    # Don't stringify credentials or unexpected shapes of credential lists.
    if named || SECRET_KEYS.includes?(key)
      return "" if value.raw.nil? || value.as_s? == ""
      return MASK
    end

    text = value.as_s? || value.to_s
    key == "export_webhook" ? webhook(text) : url(text)
  end

  # Mask userinfo and query values of every URL in `text`, keeping the
  # query parameter names.
  def self.url(text : String) : String
    # Most option values aren't URLs. Userinfo and query values can occur
    # independently, so only run the relevant substitutions.
    # A single-byte search skips long plain values before the substring search.
    return text unless text.byte_index(':') && text.byte_index("://")
    text = text.gsub(USERINFO, "#{MASK}@") if text.byte_index('@')
    return text unless text.byte_index('?') && text.byte_index('=')

    text.gsub(URL_IN_TEXT) do |address|
      next address unless query = address.byte_index('?')
      params = address.byte_slice(query)
      # Copy the visible spans without materializing each value or name.
      String.build do |io|
        io.write address.to_slice[0, query]
        offset = 0
        params.scan(QUERY_VALUE) do |match|
          io.write params.to_slice[offset...match.byte_begin(1)]
          io << MASK
          offset = match.byte_end(1)
        end
        io.write params.to_slice[offset..]
      end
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
    # All separators are ASCII. Stop at the first explicit separator,
    # remembering the first space only as a fallback for malformed entries.
    space = nil
    entry.to_slice.each_with_index do |byte, i|
      case byte
      when ':'.ord, '='.ord
        keep = i + 1
        keep += 1 if entry.byte_at?(keep) == ' '.ord
        return entry.byte_slice(0, keep) + MASK
      when ' '.ord
        space ||= i
      end
    end
    space ? entry.byte_slice(0, space + 1) + MASK : MASK
  end
end
