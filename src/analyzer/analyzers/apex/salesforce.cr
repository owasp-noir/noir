require "../../../models/analyzer"
require "../../../miniparsers/apex_extractor"

module Analyzer::Apex
  # Salesforce Apex entry points declared in `.cls` files:
  #
  # - `@RestResource(urlMapping='/x/*')` + `@HttpGet`/`@HttpPost`/... methods
  #   are served at `/services/apexrest/x/*`. Method arguments are the JSON
  #   body fields; `RestContext.request.params.get('k')` reads are query
  #   params and `.headers.get('k')` reads are headers.
  # - `@AuraEnabled static` methods are Aura/LWC actions, all POSTed to one
  #   `/aura` endpoint (`/s/sfsites/aura` on Experience Cloud sites) and
  #   dispatched on the action descriptor in the form-encoded `message`.
  #   Noir keys endpoints on (method, url), so the descriptor rides in the
  #   URL fragment, the same convention as OpenRPC's `/rpc#method`:
  #   `POST /aura#apex://CaseController/ACTION$getCases`.
  # - `webservice static` methods are SOAP operations on
  #   `/services/Soap/class/<Class>`, disambiguated by `#<method>`.
  #
  # Managed package namespace prefixes from `sfdx-project.json` are omitted.
  class Salesforce < Analyzer
    analyzer_for "apex_salesforce"

    ENTRY_RE = /@(?:RestResource|AuraEnabled)\b|\bwebservice\s+static\b|\bstatic\s+webservice\b/i

    TAGGER     = "apex_analyzer"
    REST_VERBS = {"httpget" => "GET", "httppost" => "POST", "httpput" => "PUT", "httppatch" => "PATCH", "httpdelete" => "DELETE"}
    BODYLESS   = Set{"GET", "DELETE"}

    URL_MAPPING_RE     = /\burlMapping\s*=\s*'([^']*)'/i
    QUERY_READ_RE      = /\.params\s*\.\s*get\s*\(\s*'([^']+)'\s*\)/i
    HEADER_READ_RE     = /\.headers\s*\.\s*get\s*\(\s*'([^']+)'\s*\)/i
    STATIC_RE          = /\bstatic\b/i
    WEBSERVICE_RE      = /\bwebservice\b/i
    WITHOUT_SHARING_RE = /\bwithout\s+sharing\b/i

    REQUEST_ALIAS = /\bRestRequest\s+(\w+)\s*=\s*RestContext\s*\.\s*request\s*;/i
    BODY_READ     = /(?<![\w.])(RestContext\s*\.\s*request|\w+)\s*\.\s*requestBody\b(?!\s*=(?!=))/i

    # Apex binds named arguments automatically, but a no-argument action
    # can also consume the entire payload as a Blob.
    private def reads_body?(body : String) : Bool
      code = Noir::CComments.strip(body, quotes: "'", mask_literals: true)
      aliases = code.scan(REQUEST_ALIAS).map(&.[1].downcase)
      code.scan(BODY_READ).any? { |read| read[1].includes?('.') || aliases.includes?(read[1].downcase) }
    end

    def analyze
      ordered_scan_files(get_files_by_extension(".cls")) { |path| analyze_file(path) }.each { |endpoints| @result.concat(endpoints) }
      @result
    end

    private def analyze_file(path : String) : Array(Endpoint)?
      source = read_file_content(path)
      return unless source.matches?(ENTRY_RE)
      klass = Noir::ApexExtractor.parse(source) || return
      return if klass.annotations.includes?("istest")

      rest_base = nil
      if klass.annotations.includes?("restresource") && (mapping = klass.header.match(URL_MAPPING_RE))
        rest_base = "/services/apexrest/#{mapping[1].lchop('/')}"
      end

      endpoints = [] of Endpoint
      klass.members.each do |member|
        next unless member.header.matches?(STATIC_RE)
        details = Details.new(PathInfo.new(path, member.line))

        if rest_base && (verb = member.annotations.compact_map { |a| REST_VERBS[a]? }.first?)
          params = BODYLESS.includes?(verb) ? [] of Param : member.args.map { |arg| Param.new(arg, "", "json") }
          if params.empty? && !BODYLESS.includes?(verb) && reads_body?(member.body)
            params << Param.new("body", "", "body")
          end
          member.body.scan(QUERY_READ_RE) { |m| params << Param.new(m[1], "", "query") }
          member.body.scan(HEADER_READ_RE) { |m| params << Param.new(m[1], "", "header") }
          endpoints << Endpoint.new(rest_base, verb, unique_params(params), details)
        end

        if member.annotations.includes?("auraenabled")
          params = member.args.map { |arg| Param.new(arg, "", "json") }
          endpoints << Endpoint.new("/aura#apex://#{klass.name}/ACTION$#{member.name}", "POST", params, details)
        end

        if member.header.matches?(WEBSERVICE_RE)
          params = [Param.new("SOAPAction", "", "header"), Param.new("Content-Type", "text/xml; charset=utf-8", "header")]
          params.concat(member.args.map { |arg| Param.new(arg, "", "json") })
          endpoints << Endpoint.new("/services/Soap/class/#{klass.name}##{member.name}", "POST", params, details)
        end
      end

      if klass.header.matches?(WITHOUT_SHARING_RE)
        tag = Tag.new("apex-without-sharing", "Apex class runs without sharing: record-level access is not enforced", TAGGER)
        endpoints.map! { |endpoint| endpoint.add_tag(tag); endpoint }
      end
      endpoints
    end
  end
end
