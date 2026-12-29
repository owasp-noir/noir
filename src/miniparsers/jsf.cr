require "../utils/xml_comments"
require "../utils/url_path"

module Noir::Jsf
  extend self
  record View, query : Array(String), fields : Array(String), form_line : Int32?

  NAMESPACE = /\A(?:jakarta\.faces\.|https?:\/\/(?:java\.sun\.com|xmlns\.jcp\.org)\/jsf\/)(html|core|facelets)\z/
  INPUTS    = %w[inputText inputTextarea inputSecret inputHidden inputFile selectOneMenu selectOneListbox selectOneRadio selectManyCheckbox selectManyListbox selectManyMenu selectBooleanCheckbox]

  def mappings(source : String) : Array(String)
    return [] of String unless source.includes?("FacesServlet")
    doc = XmlComments.parse(source)
    names = Set(String).new
    doc.xpath_nodes("//*[local-name()='servlet']").each do |node|
      type = child(node, "servlet-class")
      next unless type.in?("jakarta.faces.webapp.FacesServlet", "javax.faces.webapp.FacesServlet")
      name = child(node, "servlet-name")
      names << name unless name.empty?
    end
    patterns = [] of String
    doc.xpath_nodes("//*[local-name()='servlet-mapping']").each do |mapping|
      next unless names.includes?(child(mapping, "servlet-name"))
      mapping.xpath_nodes("./*[local-name()='url-pattern']").each do |pattern|
        value = pattern.content.strip
        patterns << value unless value.empty?
      end
    end
    patterns.uniq!
  rescue XML::Error
    [] of String
  end

  private def child(node, name)
    node.xpath_node("./*[local-name()='#{name}']").try(&.content.strip) || ""
  end

  def urls(file : String, patterns : Array(String)?) : Array(String)
    return [file] unless patterns
    stem = file.rchop(".xhtml")
    patterns.compact_map do |pattern|
      if pattern.starts_with?("*.")
        stem + pattern.lchop('*')
      elsif pattern.ends_with?("/*")
        URLPath.absolute_join(pattern.rchop("/*"), file)
      elsif pattern.in?(stem, file)
        pattern
      elsif pattern == "/"
        file
      end
    end.uniq!
  end

  def view(source : String) : View?
    return unless source.includes?("jakarta.faces.") || source.includes?("/jsf/")
    root = XmlComments.parse(source).root || return
    ViewReader.new.read(root)
  rescue XML::Error
    nil
  end

  # Carry the active form prefix down the tree. Pruning an invisible
  # subtree once avoids walking the ancestors of every control.
  private class ViewReader
    @query = [] of String
    @fields = [] of String
    @form_line : Int32?
    @recognized = false

    def read(root)
      visit(root, nil)
      View.new(@query.uniq!, @fields.uniq!, @form_line) if @recognized
    end

    private def visit(node : XML::Node, prefix : String?) : Nil
      return if node["rendered"]?.try(&.downcase) == "false"
      ns = node.namespace.try(&.href).try { |uri| NAMESPACE.match(uri).try(&.[1]) }
      if ns
        name = node.name
        return if ns == "facelets" && name == "remove"
        @recognized = true
        if ns == "core" && name == "viewParam"
          literal(node["name"]?).try { |key| @query << key }
        elsif ns == "html" && name == "form"
          # Crystal versions before XML::Node#line_number need the libxml2 line.
          @form_line ||= node.to_unsafe.value.line.to_i
          prefix = case node["prependId"]?.try(&.downcase)
                   when "false"     then ""
                   when "true", nil then literal(node["id"]?)
                   end
        elsif ns == "html" && prefix && INPUTS.includes?(name) && node["disabled"]?.try(&.downcase) != "true"
          if id = literal(node["id"]?)
            @fields << (prefix.empty? ? id : "#{prefix}:#{id}")
          end
        end
      end
      child = node.first_element_child
      while child
        visit(child, prefix)
        child = child.next_element
      end
    end

    private def literal(value)
      value if value && !value.empty? && !value.includes?('{')
    end
  end
end
