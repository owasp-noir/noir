require "yaml"

module Noir::TraefikCompose
  # Compose declares provider labels on a service or its Swarm deploy block.
  # Read only those two label collections, including lists and mappings.
  def self.each_router_rule(document : YAML::Any, & : String ->)
    return unless root = document.as_h?
    return unless services = root[YAML::Any.new("services")]?.try(&.as_h?)

    services.each_value do |node|
      next unless service = node.as_h?
      each_label_rule(service[YAML::Any.new("labels")]?) { |rule| yield rule }
      deploy_labels = service[YAML::Any.new("deploy")]?.try(&.as_h?).try(&.[YAML::Any.new("labels")]?)
      each_label_rule(deploy_labels) { |rule| yield rule }
    end
  end

  private def self.each_label_rule(labels : YAML::Any?, & : String ->)
    return unless labels
    if mapping = labels.as_h?
      mapping.each do |name, value|
        key = name.as_s? || next
        next unless key.starts_with?("traefik.http.routers.") && key.ends_with?(".rule")
        rule = value.as_s?
        yield rule if rule && !rule.blank?
      end
    elsif sequence = labels.as_a?
      sequence.each do |entry|
        text = entry.as_s? || next
        match = text.match(/\Atraefik\.http\.routers\.[^.]+\.rule[ \t]*=[ \t]*(.+)\z/) || next
        rule = match[1].strip
        if rule.size >= 2 && rule[0].in?('\'', '"') && rule.ends_with?(rule[0])
          rule = rule[1...-1]
        end
        yield rule unless rule.blank?
      end
    end
  end
end
