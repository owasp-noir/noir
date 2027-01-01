# The Windows SDK exposes the same SQLite API via winsqlite3.lib.
{% if flag?(:win32) %}
  @[Link("winsqlite3")]
{% else %}
  @[Link("sqlite3")]
{% end %}
lib LibNoirSQLite
  type Database = Void*
  type Statement = Void*

  OPEN_READWRITE =   2
  DONE           = 101

  fun open = sqlite3_open_v2(path : UInt8*, db : Database*, flags : Int32, vfs : UInt8*) : Int32
  fun errmsg = sqlite3_errmsg(db : Database) : UInt8*
  fun exec = sqlite3_exec(db : Database, sql : UInt8*, callback : Void*, context : Void*, error : UInt8**) : Int32
  fun prepare = sqlite3_prepare_v2(db : Database, sql : UInt8*, bytes : Int32, statement : Statement*, tail : UInt8**) : Int32
  fun bind_int = sqlite3_bind_int(statement : Statement, index : Int32, value : Int32) : Int32
  fun bind_null = sqlite3_bind_null(statement : Statement, index : Int32) : Int32
  fun bind_text = sqlite3_bind_text(statement : Statement, index : Int32, value : UInt8*, bytes : Int32, destructor : Void*) : Int32
  fun step = sqlite3_step(statement : Statement) : Int32
  fun reset = sqlite3_reset(statement : Statement) : Int32
  fun finalize = sqlite3_finalize(statement : Statement) : Int32
  fun close = sqlite3_close(db : Database) : Int32
end

# One connection owns all prepared statements for the lifetime of a report.
class Noir::SQLiteWriter
  class Error < Exception
  end

  # SQLITE_TRANSIENT copies the bytes before the Crystal string can be collected.
  private TRANSIENT = Pointer(Void).new(UInt64::MAX)

  @statements = [] of LibNoirSQLite::Statement

  private def initialize(@db : LibNoirSQLite::Database)
  end

  def self.write(path : String, & : self ->) : Nil
    status = LibNoirSQLite.open(path, out handle, LibNoirSQLite::OPEN_READWRITE, nil)
    raise Error.new("Cannot allocate SQLite connection") if handle.null?

    writer = new(handle)
    begin
      writer.check(status)
      writer.exec("PRAGMA foreign_keys = ON; BEGIN;")
      yield writer
      writer.exec("COMMIT")
    ensure
      # Closing an uncommitted database rolls back the entire report.
      writer.close
    end
  end

  protected def close
    @statements.each { |statement| LibNoirSQLite.finalize(statement) }
    LibNoirSQLite.close(@db)
  end

  protected def check(code : Int32) : Nil
    raise Error.new(String.new(LibNoirSQLite.errmsg(@db))) unless code.zero?
  end

  def exec(sql : String) : Nil
    check LibNoirSQLite.exec(@db, sql, nil, nil, nil)
  end

  def prepare(sql : String) : LibNoirSQLite::Statement
    check LibNoirSQLite.prepare(@db, sql, sql.bytesize, out statement, nil)
    @statements << statement
    statement
  end

  # Every execution binds all columns, including NULLs, before reusing the
  # statement. Explicit byte lengths preserve embedded NULs.
  def insert(statement : LibNoirSQLite::Statement, *values) : Nil
    values.each_with_index(1) do |value, index|
      case value
      when String
        check LibNoirSQLite.bind_text(statement, index, value, value.bytesize, TRANSIENT)
      when Int32
        check LibNoirSQLite.bind_int(statement, index, value)
      when Nil
        check LibNoirSQLite.bind_null(statement, index)
      else
        raise Error.new("Unsupported SQLite parameter type")
      end
    end
    result = LibNoirSQLite.step(statement)
    check(result) unless result == LibNoirSQLite::DONE
    check LibNoirSQLite.reset(statement)
  end
end
