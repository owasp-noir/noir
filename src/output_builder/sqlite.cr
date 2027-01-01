require "../models/output_builder"
require "../ext/sqlite"

@[Noir::OutputFormat(name: "sqlite", description: "SQLite database (requires -o)", order: 56, structured: true)]
class OutputBuilderSqlite < OutputBuilder
  # Child tables are clustered by parent and position. Repeated names are
  # distinct rows, and a join needs no separate index on endpoint_id.
  private SCHEMA = <<-SQL
    PRAGMA user_version = 1;
    CREATE TABLE endpoints (
      id INTEGER PRIMARY KEY, method TEXT NOT NULL, url TEXT NOT NULL,
      protocol TEXT NOT NULL, technology TEXT
    );
    CREATE TABLE params (
      endpoint_id INTEGER REFERENCES endpoints(id), position INTEGER,
      name TEXT NOT NULL, param_type TEXT NOT NULL,
      PRIMARY KEY (endpoint_id, position)
    ) WITHOUT ROWID;
    CREATE TABLE tags (
      endpoint_id INTEGER REFERENCES endpoints(id), position INTEGER, name TEXT NOT NULL,
      PRIMARY KEY (endpoint_id, position)
    ) WITHOUT ROWID;
    CREATE TABLE projects (
      endpoint_id INTEGER REFERENCES endpoints(id), name TEXT,
      PRIMARY KEY (endpoint_id, name)
    ) WITHOUT ROWID;
    CREATE TABLE sources (
      endpoint_id INTEGER REFERENCES endpoints(id), position INTEGER, path TEXT NOT NULL, line INTEGER,
      PRIMARY KEY (endpoint_id, position)
    ) WITHOUT ROWID;
    CREATE TABLE passive_results (
      id INTEGER PRIMARY KEY, rule_id TEXT NOT NULL, name TEXT NOT NULL,
      severity TEXT NOT NULL, file_path TEXT NOT NULL, line_number INTEGER NOT NULL
    );
    CREATE TABLE errors (id INTEGER PRIMARY KEY, tech TEXT NOT NULL, message TEXT NOT NULL);
    SQL

  def print(endpoints : Array(Endpoint), passive_results : Array(PassiveScanResult) = [] of PassiveScanResult)
    raise Noir::SQLiteWriter::Error.new("SQLite output requires -o PATH") if @output_file.empty? || @output_file == "-"

    # Never open an existing destination as a database. Publish the finished
    # file only after a successful commit, on the same filesystem.
    target = File.expand_path(@output_file)
    check_destination(target)
    temporary = File.tempfile("noir", ".sqlite", dir: File.dirname(target))
    begin
      temporary.close
      Noir::SQLiteWriter.write(temporary.path) do |db|
        db.exec(SCHEMA)
        write_endpoints(db, endpoints) unless endpoints.empty?
        write_findings(db, passive_results) unless passive_results.empty?
        unless analyzer_failures.empty?
          error = db.prepare("INSERT INTO errors (tech, message) VALUES (?, ?)")
          analyzer_failures.each { |failure| db.insert(error, failure.tech, failure.message) }
        end
      end
      check_destination(target)
      File.rename(temporary.path, target)
    ensure
      File.delete?(temporary.path)
    end
  rescue ex : IO::Error
    raise Noir::SQLiteWriter::Error.new("Cannot write SQLite report: #{ex.message}", cause: ex)
  end

  private def check_destination(target : String)
    # Old journal files must never be replayed against a replacement.
    if %w[-journal -wal -shm].any? { |suffix| File.exists?(target + suffix) }
      raise Noir::SQLiteWriter::Error.new("SQLite journal or WAL present. Choose another output file.")
    end
    if info = File.info?(target, follow_symlinks: false)
      raise Noir::SQLiteWriter::Error.new("SQLite output requires a regular file") unless info.file?
    end
  end

  private def write_endpoints(db, endpoints)
    row = db.prepare("INSERT INTO endpoints VALUES (?, ?, ?, ?, ?)")
    param = db.prepare("INSERT INTO params VALUES (?, ?, ?, ?)")
    tag = db.prepare("INSERT INTO tags VALUES (?, ?, ?)")
    project = db.prepare("INSERT INTO projects VALUES (?, ?)")
    source = db.prepare("INSERT INTO sources VALUES (?, ?, ?, ?)") if any_to_bool(@options["include_path"]?)
    endpoints.each_with_index(1) do |endpoint, id|
      details = endpoint.details
      db.insert(row, id, endpoint.method, endpoint.url, endpoint.protocol, details.technology)
      endpoint.params.each_with_index(1) { |p, i| db.insert(param, id, i, p.name, p.param_type) }
      endpoint.tags.each_with_index(1) { |t, i| db.insert(tag, id, i, t.name) }
      if details.origins.empty?
        db.insert(project, id, details.project) unless details.project.empty? || details.project == "."
      else
        details.origin_projects.each do |name|
          db.insert(project, id, name) unless name.empty? || name == "."
        end
      end
      if source
        details.code_paths.each_with_index(1) { |path, i| db.insert(source, id, i, path.path, path.line) }
      end
    end
  end

  private def write_findings(db, results)
    row = db.prepare("INSERT INTO passive_results (rule_id, name, severity, file_path, line_number) VALUES (?, ?, ?, ?, ?)")
    results.each do |result|
      db.insert(row, result.id, result.info.name, result.info.severity, result.file_path, result.line_number)
    end
  end
end
