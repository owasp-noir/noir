require "../../spec_helper"
require "../../../src/output_builder/sqlite"

# Reopen the file read-only using the same system library. No sqlite3
# executable or external language runtime is needed by the suite.
lib LibNoirSQLite
  fun column_text = sqlite3_column_text(statement : Statement, index : Int32) : UInt8*
  fun column_bytes = sqlite3_column_bytes(statement : Statement, index : Int32) : Int32
end

private def sqlite_scalar(path : String, sql : String) : String
  status = LibNoirSQLite.open(path, out db, 1, nil)
  begin
    status.should eq(0)
    LibNoirSQLite.prepare(db, sql, sql.bytesize, out statement, nil).should eq(0)
    begin
      LibNoirSQLite.step(statement).should eq(100)
      value = LibNoirSQLite.column_text(statement, 0)
      String.new(value, LibNoirSQLite.column_bytes(statement, 0))
    ensure
      LibNoirSQLite.finalize(statement)
    end
  ensure
    LibNoirSQLite.close(db)
  end
end

private def with_sqlite_report(*, paths = false, &)
  file = File.tempfile(".db")
  file.close
  begin
    options = create_test_options
    options["output"] = YAML::Any.new(file.path)
    options["include_path"] = YAML::Any.new(paths)
    builder = OutputBuilderSqlite.new(options)
    builder.io = io = IO::Memory.new
    yield builder, file.path
    io.size.should eq(0)
  ensure
    File.delete?(file.path)
  end
end

describe OutputBuilderSqlite do
  it "round-trips related rows, repeated names, embedded NULs and nullable fields" do
    with_sqlite_report(paths: true) do |builder, path|
      details = Details.new(PathInfo.new("src/한글.cr", 42))
      details.add_path(PathInfo.new("other.cr"))
      details.technology = "crystal"
      details.origins = %w[a b a].map { |project| Origin.new("crystal", "code", project) }
      url = "/a'b\0café"
      endpoint = Endpoint.new(url, "GET", [Param.new("x", "hidden-value", "query"), Param.new("x", "", "form")], details)
      endpoint.add_tag(Tag.new("tag", "", "test"))
      rule = PassiveScan.new(YAML.parse(%(id: example\ninfo: {name: 'Review', severity: high})))
      finding = PassiveScanResult.new(rule, "test.cr", 7, "hidden-extract")
      builder.analyzer_failures = [AnalyzerFailure.new("example", "bad\ninput")]
      builder.print([endpoint, Endpoint.new("/", "POST")], [finding])

      sqlite_scalar(path, "PRAGMA integrity_check").should eq("ok")
      sqlite_scalar(path, "SELECT count(*) FROM pragma_foreign_key_check").should eq("0")
      sqlite_scalar(path, "SELECT url FROM endpoints WHERE id = 1").should eq(url)
      sqlite_scalar(path, "SELECT technology IS NULL FROM endpoints WHERE id = 2").should eq("1")
      sqlite_scalar(path, "SELECT count(*) FROM params WHERE endpoint_id=1 AND name='x'").should eq("2")
      sqlite_scalar(path, "SELECT param_type FROM params WHERE position=2").should eq("form")
      sqlite_scalar(path, "SELECT method || name FROM endpoints JOIN tags ON endpoint_id=id").should eq("GETtag")
      sqlite_scalar(path, "SELECT count(*) FROM projects WHERE endpoint_id=1").should eq("2")
      sqlite_scalar(path, "SELECT path || ':' || line FROM sources WHERE position=1").should eq("src/한글.cr:42")
      sqlite_scalar(path, "SELECT line IS NULL FROM sources WHERE position=2").should eq("1")
      sqlite_scalar(path, "SELECT rule_id || severity || line_number FROM passive_results").should eq("examplehigh7")
      sqlite_scalar(path, "SELECT message FROM errors").should eq("bad\ninput")
      File.read(path).should_not contain("hidden-")
    end
  end

  it "keeps paths opt-in and replaces the previous report with a valid empty database" do
    with_sqlite_report do |builder, path|
      details = Details.new(PathInfo.new("private.cr", 1))
      details.project = "demo"
      builder.print([Endpoint.new("/", "GET", details)])
      sqlite_scalar(path, "SELECT name FROM projects").should eq("demo")
      sqlite_scalar(path, "SELECT count(*) FROM sources").should eq("0")
      builder.print([] of Endpoint)
      sqlite_scalar(path, "PRAGMA user_version").should eq("1")
      sqlite_scalar(path, "SELECT count(*) FROM endpoints").should eq("0")
      sqlite_scalar(path, "SELECT count(*) FROM projects").should eq("0")
    end
  end

  it "leaves the previous file intact if a journal is present" do
    with_sqlite_report do |builder, path|
      File.write(path, "original")
      File.write(path + "-wal", "busy")
      begin
        expect_raises(Noir::SQLiteWriter::Error, /WAL/) { builder.print([] of Endpoint) }
        File.read(path).should eq("original")
      ensure
        File.delete?(path + "-wal")
      end
    end
  end

  it "requires an output file when called directly" do
    expect_raises(Noir::SQLiteWriter::Error, /requires -o/) do
      OutputBuilderSqlite.new(create_test_options).print([] of Endpoint)
    end
  end
end

describe Noir::SQLiteWriter do
  it "rolls back and releases the database on a failed insert" do
    with_sqlite_report do |builder, path|
      builder.print([] of Endpoint)
      expect_raises(Noir::SQLiteWriter::Error, /UNIQUE/) do
        Noir::SQLiteWriter.write(path) do |db|
          row = db.prepare("INSERT INTO errors VALUES (?, ?, ?)")
          2.times { db.insert(row, 1, "example", "bad") }
        end
      end
      sqlite_scalar(path, "SELECT count(*) FROM errors").should eq("0")
    end
  end
end
