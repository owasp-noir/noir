require "../utils/c_comments"

# A JSP page interleaves template text, server comments and Java scripting
# elements. Only a scriptlet treats // and /* as Java comments. In markup
# those sequences may be URLs, text or part of an HTML attribute.
module Noir::JspSource
  def self.for_analysis(source : String) : String
    return source unless source.includes?("<%")
    String.build(source.bytesize) do |io|
      each_fragment(source) do |kind, fragment|
        case kind
        when :markup
          io << fragment
        when :java
          io << Noir::CComments.strip(fragment)
        when :server_comment
          fragment.to_slice.each { |byte| io.write_byte(byte) if byte == 10 }
        end
      end
    end
  end

  # A server comment may contain complete scriptlets, including their %>
  # delimiters. Keep scripting delimiters outside the Java fragment so a
  # trailing // comment cannot consume the closing tag.
  private def self.each_fragment(source : String, &)
    cursor = 0
    while opening = source.byte_index("<%", cursor)
      if source.byte_slice(opening, 4) == "<%--"
        yield :markup, source.byte_slice(cursor, opening - cursor)
        closing = source.byte_index("--%>", opening + 4)
        cursor = closing ? closing + 4 : source.bytesize
        yield :server_comment, source.byte_slice(opening, cursor - opening)
      else
        start = opening + 2
        yield :markup, source.byte_slice(cursor, start - cursor)
        cursor = source.byte_index("%>", start) || source.bytesize
        yield :java, source.byte_slice(start, cursor - start)
      end
    end
    yield :markup, source.byte_slice(cursor)
  end
end
