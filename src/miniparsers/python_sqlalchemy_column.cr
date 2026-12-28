require "./python_source_index"

# SQLAlchemy assigns an unnamed declarative Column its attribute name.
# Resolve only a column on the class visible at the use site. A property,
# an unrelated object with a .name, or a missing model provides no evidence.
module Noir::PythonSQLAlchemyColumn
  extend self
  private alias Index = PythonSourceIndex
  alias Resolver = Proc(String, String, String, Tuple(String, String, String)?)
  private TYPES = %w[Integer SmallInteger BigInteger Boolean String Unicode Text UnicodeText Date DateTime
    Time Float Numeric DECIMAL LargeBinary JSON Enum Interval Uuid UUID ARRAY]

  def resolve(reference : String, caller : Index, row : Int32, path : String, source : String, resolver : Resolver) : String?
    return unless reference.matches?(/\A\w+(?:\.\w+){1,2}\z/)
    return if caller.visible_binding(reference, nil, row)
    owner, _, field = reference.rpartition('.')
    index = caller
    binding = caller.visible_binding(owner.partition('.').first, nil, row)
    if binding.is_a?(Index::Import) && binding.branch.always?
      path, source, owner = resolver.call(path, source, owner) || return
      index = Index.parse(source)
      return if index.visible_binding("#{owner}.#{field}", nil, Int32::MAX)
      binding = index.visible_binding(owner, nil, Int32::MAX)
    elsif owner.includes?('.')
      return
    end
    return unless binding.is_a?(Index::Declaration) && index.class_rows.has_key?(binding.row)
    # An unattached SQLAlchemy Column has no inferred name.
    return if binding.bases.empty?
    table = index.visible_binding("__tablename__", binding.row, binding.end_row + 1)
    return unless table.is_a?(Index::Assignment) && table.scope == binding.row && table.literal
    return if table.conditional
    column(index, binding, field, path, source, resolver, true)
  end

  private def column(index, owner, field, path, source, resolver, allow_synonym) : String?
    member = index.visible_binding(field, owner.row, owner.end_row + 1)
    case member
    when Index::Assignment
      return unless member.scope == owner.row && member.kind == "call"
      return if member.conditional
      call = index.calls.find { |c| c.start_byte == member.start_byte && c.end_byte == c.start_byte + member.value.bytesize } || return
    when Index::Declaration
      return unless allow_synonym && member.scope == owner.row
      decorators = index.decorators[member.row]? || return
      return unless decorators.size == 1 && index.import_target(decorators.first, owner.row, member.row) == "sqlalchemy.orm.declared_attr"
      call = index.returned_call(member.row) || return
    else
      return
    end
    return if call.args.any?(&.kind.in?("list_splat", "dictionary_splat"))
    target = index.import_target(call.callee, call.scope, call.row)
    if allow_synonym && target == "sqlalchemy.orm.synonym"
      key = call.argument(0, "name").try(&.literal) || return
      return column(index, owner, key, path, source, resolver, false)
    end
    return unless member.is_a?(Index::Assignment)
    return unless target.in?("sqlalchemy.Column", "sqlalchemy.schema.Column", "sqlalchemy.orm.mapped_column")
    if named = call.args.find(&.keyword.==("name"))
      return named.literal
    end
    first = call.args.first?
    return field unless first && first.keyword.nil?
    return first.literal if first.literal
    # A nonliteral first argument could itself evaluate to a column name.
    # Require a known SQL type or a helper returning such a type.
    ref = first.reference || return
    return field if sql_type?(index.import_target(ref, owner.row, call.row))
    return unless first.kind == "call" && index.import_target(ref, owner.row, call.row)
    _, code, name = resolver.call(path, source, ref) || return
    helper = Index.parse(code)
    fn = helper.visible_binding(name, nil, Int32::MAX)
    return unless fn.is_a?(Index::Declaration)
    return if helper.decorators.has_key?(fn.row)
    result = helper.returned_call(fn.row) || return
    field if sql_type?(helper.import_target(result.callee, fn.row, result.row))
  end

  private def sql_type?(target)
    return false unless target
    mod, _, type = target.rpartition('.')
    mod.in?("sqlalchemy", "sqlalchemy.types", "sqlalchemy.sql.sqltypes") && TYPES.includes?(type)
  end
end
