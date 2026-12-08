require "../../../models/detector"
require "../../../models/code_locator"

module Detector::Mobile
  class Ios < Detector
    # Registers Info.plist / .entitlements paths in `CodeLocator`.
    detector_for "ios", extensions: %w[.plist .entitlements], idempotent: false

    XML_COMMENT_RE = /<!--.*?-->/m

    def detect(filename : String, file_contents : String) : Bool
      locator = CodeLocator.instance
      ext = File.extname(filename).downcase

      if ext == ".plist" && file_contents.includes?("CFBundleURLTypes") &&
         file_contents.gsub(XML_COMMENT_RE, "").includes?("CFBundleURLTypes")
        locator.push(Noir::LocatorKeys::IOS_INFO_PLIST, filename)
        return true
      end

      if ext == ".entitlements" && file_contents.includes?("com.apple.developer.associated-domains") &&
         file_contents.gsub(XML_COMMENT_RE, "").includes?("com.apple.developer.associated-domains")
        locator.push(Noir::LocatorKeys::IOS_ENTITLEMENTS, filename)
        return true
      end

      false
    end
  end
end
