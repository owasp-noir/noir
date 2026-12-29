# Symfony's RouteCollection keeps one route per name, the one added last. The
# analyzer names routes from parallel workers, hence the lock.
class Noir::SymfonyRouteNames
  # A declaration's place in the file that holds it. `group` is not 0 for one
  # that is added when a variable goes out of scope, and `natural` is its rank
  # in the other order Symfony versions sort files in.
  record Step, rank : Int32, group : UInt64 = 0_u64, natural : Int32? = nil do
    def before?(other : Step) : Bool?
      return if group != other.group
      earlier = rank < other.rank
      earlier if earlier == ((natural || rank) < (other.natural || other.rank))
    end
  end

  # The places of the root file and of each import on the way, then its own.
  alias Order = Array(Step)

  # A name one route takes in an app, a NUL in it standing for a part that is
  # not known. `php` tells that PHP configuration mounts the route, `declared`
  # that it declares it, `localized` that the name ends with a locale. One
  # `of_locale` only takes such names.
  record Claim, app : String, name : String, order : Order, environment : String? = nil,
    php : Bool = false, declared : Bool = false, certain : Bool = true,
    localized : Bool = false, of_locale : Bool = false do
    def known? : Bool
      !name.includes?('\0')
    end

    # Whether both can be the same name.
    def meets?(other : Claim) : Bool
      return false if other.of_locale && !localized
      return name == other.name if known? && other.known?
      return other.meets?(self) if known?
      head, _, rest = name.partition('\0')
      tail = rest.rpartition('\0').last
      if other.known?
        other.name.size >= head.size + tail.size && other.name.starts_with?(head) && other.name.ends_with?(tail)
      else
        first, _, rest = other.name.partition('\0')
        last = rest.rpartition('\0').last
        (head.starts_with?(first) || first.starts_with?(head)) && (tail.ends_with?(last) || last.ends_with?(tail))
      end
    end
  end

  # Next to more names that are not known, no name counts as the last one.
  MAX_UNKNOWN = 256

  @claims = {} of Tuple(String, String) => Array(Claim)
  # Each app's claims, all of them and those of a name that is not known.
  @apps = {} of String => Array(Claim)
  @unknown = {} of String => Array(Claim)
  @lock = Mutex.new

  # Whether `one` is added before `other`. Nil when the source does not tell.
  def self.before?(one : Order, other : Order) : Bool?
    one.each_with_index do |step, index|
      return unless across = other[index]?
      return step.before?(across) unless step == across
    end
    nil
  end

  def add(claim : Claim) : Nil
    @lock.synchronize do
      (@claims[{claim.app, claim.name}] ||= [] of Claim) << claim
      (@apps[claim.app] ||= [] of Claim) << claim
      (@unknown[claim.app] ||= [] of Claim) << claim unless claim.known?
    end
  end

  # Whether another route takes the name. One that PHP configuration declares
  # has to be the last for certain, also of the names that are not known. Any
  # other goes only when certainly replaced. YAML and attributes alone are not
  # compared. An environment's routes are alternatives to the shared ones
  # before them.
  def replaced?(claim : Claim) : Bool
    @lock.synchronize do
      others = @claims[{claim.app, claim.name}]?
      next true if claim.known? && others && replacing?(claim, others)
      next false unless claim.declared
      unknown = @unknown[claim.app]? || next false
      unknown.size > MAX_UNKNOWN || replacing?(claim, claim.known? ? unknown : @apps[claim.app])
    end
  end

  private def replacing?(claim : Claim, others : Array(Claim)) : Bool
    # The last one added is most often the last one read.
    others.reverse_each.any? do |other|
      next false if other == claim || !(other.php || claim.php) || !claim.meets?(other)
      next false unless other.environment.nil? || other.environment == claim.environment
      # One declaration's names, a locale each, are different ones.
      next false if claim.declared && other.order == claim.order
      earlier = SymfonyRouteNames.before?(claim.order, other.order)
      claim.declared ? earlier != false : (earlier == true && other.certain)
    end
  end
end
