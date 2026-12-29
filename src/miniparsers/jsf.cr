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
    doc = XmlComments.parse(source)
    query = [] of String
    fields = [] of String
    form_line = nil
    recognized = false
    doc.xpath_nodes("//*").each do |node|
      ns = library(node) || next
      next if removed?(node)
      recognized = true
      if ns == "core" && node.name == "viewParam"
        name = literal(node["name"]?) || next
        query << name
      elsif ns == "html" && node.name == "form"
        # Read the libxml2 element line on Crystal versions before XML::Node#line_number.
        form_line ||= node.to_unsafe.value.line.to_i
        # A dynamic naming policy leaves the form reachable but its keys unknown.
        prepend = node["prependId"]?.try(&.downcase)
        next unless prepend.in?(nil, "false", "true")
        prefix = prepend == "false" ? "" : literal(node["id"]?)
        next unless prefix
        node.xpath_nodes(".//*").each do |field|
          next unless library(field) == "html" && INPUTS.includes?(field.name)
          next if field["disabled"]? == "true" || removed?(field)
          id = literal(field["id"]?) || next
          fields << (prefix.empty? ? id : "#{prefix}:#{id}")
        end
      end
    end
    View.new(query.uniq!, fields.uniq!, form_line) if recognized
  rescue XML::Error
    nil
  end

  private def library(node)
    node.namespace.try(&.href).try { |uri| NAMESPACE.match(uri).try(&.[1]) }
  end

  private def literal(value)
    value if value && !value.empty? && !value.includes?('{')
  end

  private def removed?(node)
    cursor = node
    while cursor
      return true if cursor.name == "remove" && library(cursor) == "facelets"
      return true if cursor["rendered"]? == "false"
      cursor = cursor.parent
    end
    false
  end
end
