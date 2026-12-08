require "../../../models/detector"
require "../../../utils/yaml"
require "../../../utils/json"
require "../../../models/code_locator"

module Detector::Specification
  class AwsCloudformation < Detector
    # Registers each template path in `CodeLocator`.
    detector_for "aws_cloudformation", extensions: %w[.yaml .yml .json], idempotent: false

    SAM_TRANSFORM = "AWS::Serverless-2016-10-31"

    # Every `.yml`/`.yaml`/`.json` in the tree reaches this gate, so the
    # two-`includes?` chain it replaces was walking the whole corpus twice.
    CANDIDATE_MARKER = Regex.union("AWSTemplateFormatVersion", SAM_TRANSFORM)

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)

      detected = if filename.ends_with?(".json")
                   detect_json(filename, file_contents)
                 else
                   detect_yaml(filename, file_contents)
                 end

      CodeLocator.instance.push(Noir::LocatorKeys::AWS_CLOUDFORMATION_SPEC, filename) if detected
      detected
    end

    private def detect_yaml(filename : String, content : String) : Bool
      return false unless cloudformation_candidate?(content)

      data = YAML.parse(content)
      root = data.as_h?
      return false unless root

      return true if root.has_key?(YAML::Any.new("AWSTemplateFormatVersion"))
      transform = root[YAML::Any.new("Transform")]?
      transform_includes_sam?(transform)
    rescue e
      record_unparsable_document(filename, e)
      false
    end

    private def detect_json(filename : String, content : String) : Bool
      return false unless cloudformation_candidate?(content)

      data = parse_json_lenient(content)
      root = data.as_h?
      return false unless root

      return true if root.has_key?("AWSTemplateFormatVersion")
      transform = root["Transform"]?
      json_transform_includes_sam?(transform)
    rescue e
      record_unparsable_document(filename, e)
      false
    end

    private def transform_includes_sam?(node : YAML::Any?) : Bool
      return false if node.nil?
      if str = node.as_s?
        return str.includes?(SAM_TRANSFORM)
      end
      if arr = node.as_a?
        return arr.any? { |item| transform_includes_sam?(item) }
      end
      false
    end

    private def json_transform_includes_sam?(node : JSON::Any?) : Bool
      return false if node.nil?
      if str = node.as_s?
        return str.includes?(SAM_TRANSFORM)
      end
      if arr = node.as_a?
        return arr.any? { |item| json_transform_includes_sam?(item) }
      end
      false
    end

    private def cloudformation_candidate?(content : String) : Bool
      content_matches?(content, CANDIDATE_MARKER)
    end
  end
end
