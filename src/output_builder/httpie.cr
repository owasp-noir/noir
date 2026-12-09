require "../models/output_builder"
require "../models/endpoint"
require "../utils/http_symbols"
require "../utils/curl_command"
require "json"

@[Noir::OutputFormat(name: "httpie", description: "HTTPie commands", order: 100)]
class OutputBuilderHttpie < OutputBuilder
  def print(endpoints : Array(Endpoint))
    endpoints.each do |endpoint|
      next if endpoint.non_http? || endpoint.regex_path? # deep links, CLI commands and regex routes aren't requests
      baked = bake_endpoint(endpoint.url, endpoint.params, typed_body: true)

      option_parts = [] of String
      request_items = [] of String

      has_file = endpoint.params.any? { |p| p.request_type == "file" }

      if has_file
        # File uploads need `--form` with `field@filename`. Without this,
        # HTTPie dropped every `param_type: file` the same way curl did.
        option_parts << "--form"
        endpoint.params.each do |param|
          case param.request_type
          when "form"
            request_items << CurlCommand.shell_quote("#{item_name(param.name)}=#{item_value(param.value)}")
          when "file"
            request_items << CurlCommand.shell_quote("#{item_name(param.name)}@#{CurlCommand::FILE_PLACEHOLDER}")
          end
        end
      elsif !baked[:body].empty?
        if baked[:body_type] == "json"
          begin
            json_data = JSON.parse(baked[:body])
            if json_data.as_h?
              json_data.as_h.each do |key, value|
                if value.raw.is_a?(String)
                  request_items << CurlCommand.shell_quote("#{item_name(key, json: true)}=#{item_value(value.as_s)}")
                else
                  request_items << CurlCommand.shell_quote("#{item_name(key, json: true)}:=#{value.to_json}")
                end
              end
            else
              option_parts << "--raw"
              option_parts << CurlCommand.shell_quote(baked[:body])
              request_items << CurlCommand.shell_quote("Content-Type:application/json")
            end
          rescue
            option_parts << "--raw"
            option_parts << CurlCommand.shell_quote(baked[:body])
            request_items << CurlCommand.shell_quote("Content-Type:application/json")
          end
        else
          option_parts << "--form"
          # Read the params directly instead of re-splitting the `k=v&k=v`
          # body `bake_endpoint` joined them into. That round trip has no way
          # to tell a separator from a `&` inside a value, so a form param
          # `note=a&b=c` came out as `'note=a' 'b=c'` — the real value
          # truncated and a field named `b` that the endpoint never had.
          # httpie takes everything after the first `=` as the value, so one
          # shell-quoted item per param is exact.
          endpoint.params.each do |param|
            next unless param.request_type == "form"
            request_items << CurlCommand.shell_quote("#{item_name(param.name)}=#{item_value(param.value)}")
          end
        end
      end

      expand_synthetic_http_methods(endpoint.method).each do |method|
        # HTTPie's positional parser treats a non-alphabetic method as the host.
        unless method.matches?(/\A[A-Z]+\z/)
          ob_puts "# HTTPie requires an alphabetic method. Equivalent curl command:"
          ob_puts "# #{CurlCommand.for_endpoint(method, baked, endpoint.params)}#{project_shell_comment(endpoint)}"
          next
        end
        parts = ["http"]
        parts.concat(option_parts)
        parts << CurlCommand.shell_quote(method)
        parts << CurlCommand.shell_quote(baked[:url])
        parts.concat(request_items)

        endpoint.params.each do |param|
          next unless param.request_type == "header"
          parts << CurlCommand.shell_quote("#{item_name(param.name)}: #{param.value}")
        end

        unless baked[:cookie].empty?
          cookie_value = baked[:cookie].join("; ")
          parts << CurlCommand.shell_quote("Cookie:#{cookie_value}")
        end

        ob_puts parts.join(" ") + project_shell_comment(endpoint)
      end
    end
  end

  # HTTPie splits a request item at its first `=`, `:`, `@` or `;`, so a
  # field named `@type` (JSON-LD), `a:b`, `c=d` or `a;b` came out as a file
  # upload, a header, a truncated field or an "Invalid item" error. A
  # backslash makes the next separator literal, so `\` itself is escaped too
  # (otherwise `a\@.env` became `a\\@.env` with an unescaped `@`, and a
  # trailing `\` swallowed the separator). JSON items also go through
  # HTTPie's nested-JSON syntax, where `a[b]` builds an object — so there,
  # and only there, `[`/`]` are escaped too (under `--form` HTTPie would keep
  # the backslash).
  private def item_name(name : String, json : Bool = false) : String
    name.gsub(json ? /[\\=:@;\[\]]/ : /[\\=:@;]/) { |sep| "\\#{sep}" }
  end

  # HTTPie matches the longest separator at the first unescaped position, so a
  # string value opening with `@` or `=` turns `key=@file`, `key==@file`, or
  # `key==val` into a local file-embed (`=@`, `==@`) or query (`==`) item.
  # Escaping that leading character keeps `=` as the separator and sends the
  # literal value.
  private def item_value(value : String) : String
    value.starts_with?('@') || value.starts_with?('=') ? "\\#{value}" : value
  end
end
