require "../../../models/framework_tagger"
require "../../../models/endpoint"
require "../../../miniparsers/rails_callback_chain"

# Rails-specific security tagger.
#
# `ruby_auth` already classifies authentication (Devise/Pundit/CanCanCan/…),
# so this tagger covers the other Rails controller-level security signals
# that map cleanly onto an action and are *deviations from the framework
# default* — i.e. worth a reviewer's attention rather than ambient noise:
#
#   * csrf-protection — CSRF disabled (`skip_before_action
#     :verify_authenticity_token`, `skip_forgery_protection`) or downgraded
#     (`protect_from_forgery with: :null_session`). Rails protects every
#     state-changing request by default, so an explicit opt-out is the
#     interesting case.
#   * mass-assignment — Strong Parameters bypassed (`params.permit!`,
#     `params.to_unsafe_h`, or a raw `params[:x]` hash handed to a model
#     writer like `Model.new(params[:user])`).
#   * rate-limit — Rails 8 native `rate_limit` throttle on the action.
#
# CSRF macros are read along the controller's ancestry (a `null_session`
# base controller or concern its children inherit); rate limits and mass
# assignment are read in the action's own file. A Rack::Attack initializer
# is out of scope.
@[Noir::TaggerFor(key: "rails_security", name: "Rails Security Tagger", desc: "Identifies Rails controller security signals (CSRF protection, mass assignment, rate limiting)", order: 130)]
class RailsSecurityTagger < FrameworkTagger
  # Class-level macros that turn CSRF verification OFF for (some) actions.
  CSRF_DISABLE_PATTERNS = [
    {/skip_before_action\s+:verify_authenticity_token/, "verify_authenticity_token skipped"},
    {/skip_forgery_protection/, "skip_forgery_protection"},
  ]

  # `protect_from_forgery with: :null_session` keeps the filter but lets a
  # forged request through with a blank session instead of rejecting it —
  # the usual choice for token/API controllers, and worth flagging because
  # cookie-session callers lose CSRF rejection.
  CSRF_NULL_SESSION_PATTERN = /protect_from_forgery\s+.*with:\s*:null_session/

  # Rails 8 `rate_limit to: N, within: T[, only:/except:]` declared like a
  # before_action at class scope.
  RATE_LIMIT_PATTERN = /\brate_limit\s+(?:to|within|by|with|store|name|only|except):/

  # Strong-Parameters escape hatches in an action body.
  MASS_ASSIGN_BANG_PATTERNS = [
    {/params\.permit!/, "params.permit!"},
    {/params\.to_unsafe_h(?:ash)?\b/, "params.to_unsafe_h"},
  ]

  # A raw `params[:x]` hash passed straight into a model writer (no
  # intervening `.permit`). `find`/`where` take a scalar id, so they are
  # deliberately excluded — only attribute-setting writers are risky.
  MASS_ASSIGN_WRITER_PATTERN =
    /\.(?:new|create|create!|update|update!|update_attributes|update_attributes!|assign_attributes)\s*\(\s*params\[/

  def self.target_techs : Array(String)
    ["ruby_rails"]
  end

  def initialize(options : Hash(String, YAML::Any))
    super
    @class_macro_flags = Hash(String, Array(UInt8)).new
  end

  # Every pattern `check_csrf` tests a line against.
  CSRF_ANY = begin
    sources = [] of Regex | String
    CSRF_DISABLE_PATTERNS.each { |pattern, _| sources << pattern }
    sources << CSRF_NULL_SESSION_PATTERN
    Regex.union(sources)
  end

  # Per-line flags for the two class-macro walks, computed once per file.
  #
  # `check_csrf` and `check_rate_limit` each walk from an action back to its
  # enclosing `class`, so a controller with N actions had every line above
  # them stripped and regex-tested 2N times. None of that depends on the
  # action — only `macro_applies?` does, and it only runs on a line whose
  # pattern already matched — so classify each line once and let the walks
  # skip the lines no pattern can match.
  CSRF_LINE       = 1_u8
  RATE_LIMIT_LINE = 2_u8
  CLASS_LINE      = 4_u8

  private def class_macro_flags(path : String, lines : Array(String)) : Array(UInt8)
    @class_macro_flags[path] ||= lines.map do |line|
      current = line.strip
      next 0_u8 if current.starts_with?('#')
      code = current.sub(/\s+#.*/, "")
      flags = 0_u8
      flags |= CSRF_LINE if code.matches?(CSRF_ANY)
      flags |= RATE_LIMIT_LINE if code.matches?(RATE_LIMIT_PATTERN)
      flags |= CLASS_LINE if code.starts_with?("class ")
      flags
    end
  end

  # The action's `def` from the resolved handler first, then the code
  # paths: a route drawn in routes.rb (`post "x", to: "c#a"`, member and
  # collection routes) has the routes file as its code path.
  private def locations(endpoint : Endpoint) : Array({String, Int32?})
    locations = endpoint.details.code_paths.map { |info| {info.path, info.line} }
    if (handler = endpoint.handler) && (path = handler.path)
      locations.unshift({path, handler.line})
    end
    locations.uniq
  end

  private def check_endpoint(endpoint : Endpoint)
    # Rails never CSRF-verifies GET or HEAD.
    csrf_checked = !endpoint.method.in?("GET", "HEAD")
    locations(endpoint).each do |path, line_num|
      lines = read_file_lines(path)
      next if lines.nil?
      next if line_num.nil?
      # Skip stale/out-of-range line refs: a line beyond the content we read
      # would crash the lines[idx] walks below with IndexError.
      next if line_num < 1 || line_num > lines.size
      line_idx = line_num - 1

      action_name = extract_action_name(lines, line_idx)
      flags = class_macro_flags(path, lines)

      # Each concern is independent — an action can be CSRF-disabled AND
      # rate-limited AND mass-assigning — so collect all that apply rather
      # than returning on the first hit.
      if csrf_checked
        handler = endpoint.handler
        dispatch = handler.try(&.dispatch_path) if handler.try(&.path) == path
        leaf = dispatch ? rails_chain.controller_in(dispatch) : enclosing_controller(path, line_idx)
        desc = leaf ? chain_csrf(leaf, action_name) : check_csrf(lines, line_idx, action_name, flags)
        endpoint.add_tag(Tag.new("csrf-protection", desc, "rails_security")) if desc
      end

      if desc = check_rate_limit(lines, line_idx, action_name, flags)
        endpoint.add_tag(Tag.new("rate-limit", desc, "rails_security"))
      end

      if desc = check_mass_assignment(lines, line_idx)
        endpoint.add_tag(Tag.new("mass-assignment", desc, "rails_security"))
      end
    end
  end

  # Walk backwards from the action to its enclosing class, looking for a
  # CSRF disable/downgrade macro. The nearest matching macro wins.
  private def check_csrf(lines : Array(String), action_line : Int32, action_name : String?, flags : Array(UInt8)) : String?
    idx = action_line
    while idx >= 0
      if flags[idx] & CSRF_LINE != 0
        current = Noir::RailsCallbackChain.statement(lines, idx)

        CSRF_DISABLE_PATTERNS.each do |pattern, label|
          if current.matches?(pattern) && macro_applies?(current, action_name)
            return "CSRF protection disabled (#{label}) — state-changing requests to this action are not CSRF-validated."
          end
        end

        if current.matches?(CSRF_NULL_SESSION_PATTERN) && macro_applies?(current, action_name)
          return "CSRF protection downgraded to null_session — forged requests proceed with an empty session instead of being rejected (typical for token/API controllers)."
        end
      end

      break if flags[idx] & CLASS_LINE != 0
      idx -= 1
    end

    nil
  end

  @rails_chain : Noir::RailsCallbackChain? = nil

  private def rails_chain : Noir::RailsCallbackChain
    @rails_chain ||= begin
      controllers, others = collect_files_by_extension(".rb").partition { |path| base_relative_path(path).includes?("controllers") }
      Noir::RailsCallbackChain.build(controllers, others) { |path| read_file(path) }
    end
  end

  # The controller class whose body holds `row` of `path`; nil when the row
  # sits in a module (a concern's action) or outside any class.
  private def enclosing_controller(path : String, row : Int32) : Noir::RailsCallbackChain::Klass?
    return unless source = read_file(path)
    return unless home = rails_chain.facts_for(path, source).try(&.home(row))
    rails_chain.classes[{path, home}]?.try { |klass| klass if klass.name.ends_with?("Controller") }
  end

  # The CSRF state `leaf`'s ancestry leaves `action` in: its parents' class
  # bodies run first, so the last macro that applies wins, and a plain
  # `protect_from_forgery` re-registers the verification a parent skipped.
  private def chain_csrf(leaf : Noir::RailsCallbackChain::Klass, action : String?) : String?
    desc = nil
    csrf_statements(leaf, [] of String, 0).each do |line|
      next unless macro_applies?(line, action)
      if label = CSRF_DISABLE_PATTERNS.find { |pattern, _| line.matches?(pattern) }.try(&.[1])
        desc = "CSRF protection disabled (#{label}) — state-changing requests to this action are not CSRF-validated."
      elsif line.matches?(CSRF_NULL_SESSION_PATTERN)
        desc = "CSRF protection downgraded to null_session — forged requests proceed with an empty session instead of being rejected (typical for token/API controllers)."
      elsif line.starts_with?("protect_from_forgery")
        desc = nil
      end
    end
    desc
  end

  # `klass`'s class-body statements in the order Ruby runs them: its
  # parent's first, each `include`d module's where it is included.
  private def csrf_statements(klass : Noir::RailsCallbackChain::Klass, acc : Array(String), depth : Int32) : Array(String)
    return acc if depth > 16
    if (parent = klass.parent) && (found = rails_chain.lookup(parent, klass.namespace, klass))
      csrf_statements(found, acc, depth + 1)
    end
    klass.callbacks.each do |line|
      if line.starts_with?("include")
        line.scan(/[A-Z][\w:]*/) { |m| rails_chain.lookup(m[0], klass.namespace).try { |mod| csrf_statements(mod, acc, depth + 1) } }
      else
        acc << line
      end
    end
    acc
  end

  # Rails 8 `rate_limit` is a class-level macro like before_action; walk
  # back to the class and honour only:/except:.
  private def check_rate_limit(lines : Array(String), action_line : Int32, action_name : String?, flags : Array(UInt8)) : String?
    idx = action_line
    while idx >= 0
      if flags[idx] & RATE_LIMIT_LINE != 0
        current = Noir::RailsCallbackChain.statement(lines, idx)
        if macro_applies?(current, action_name)
          return "Rate limited by Rails rate_limit — request volume to this action is throttled per client."
        end
      end

      break if flags[idx] & CLASS_LINE != 0
      idx -= 1
    end

    nil
  end

  # Scan the action body forward for Strong-Parameters bypasses.
  private def check_mass_assignment(lines : Array(String), action_line : Int32) : String?
    idx = action_line + 1
    end_idx = [action_line + 25, lines.size - 1].min

    while idx <= end_idx
      raw = lines[idx].strip
      if raw.starts_with?('#')
        idx += 1
        next
      end
      current = raw.sub(/\s+#.*/, "")
      # Stop at the next method definition (left the action body).
      break if current.starts_with?("def ") && idx > action_line

      MASS_ASSIGN_BANG_PATTERNS.each do |pattern, label|
        if current.matches?(pattern)
          return "Mass assignment risk — Strong Parameters bypassed via #{label}, allowing arbitrary model attributes to be set."
        end
      end

      if current.matches?(MASS_ASSIGN_WRITER_PATTERN)
        return "Mass assignment risk — a raw params hash is passed to a model writer without Strong Parameters filtering."
      end

      idx += 1
    end

    nil
  end

  private def extract_action_name(lines : Array(String), line_idx : Int32) : String?
    return if line_idx < 0 || line_idx >= lines.size
    match = lines[line_idx].strip.match(/def\s+(\w+)/)
    match ? match[1] : nil
  end

  # A class-level macro with `only:`/`except:` filters applies to the action
  # only if the action is (only:) / is not (except:) named in the filter.
  # With no filter it applies to every action. An unknown action name is
  # treated conservatively: skip for only:, keep for except:.
  private def macro_applies?(line : String, action_name : String?) : Bool
    if idx = line.index(/\bonly\s*:/)
      action_in_filter?(line[idx..], action_name)
    elsif idx = line.index(/\bexcept\s*:/)
      !action_in_filter?(line[idx..], action_name)
    else
      true
    end
  end

  # Detect the action across the symbol/string/`%i[]`/`%w[]` filter forms:
  #   only: :create | only: [:create, :update] | only: %i[create update]
  #   except: "create" | except: ["create"]
  # Memoized per action name — this runs per macro line per action, and
  # an interpolated literal would recompile the pattern on every check.
  @action_token_regexes = Hash(String, Regex).new

  private def action_in_filter?(line : String, action_name : String?) : Bool
    return false if action_name.nil?
    # Whole-token match (symbol/quote prefix + delimiter) so action `create`
    # is NOT matched by `:create_comment` / `except: [:show_all]`.
    action_re = @action_token_regexes[action_name] ||= /(?::|"|')#{Regex.escape(action_name)}(?:"|'|,|\s|\]|\)|$)/
    return true if line.matches?(action_re)
    if m = line.match(/%[iIwW]\[([^\]]*)\]/)
      return m[1].split.includes?(action_name)
    end
    false
  end
end
