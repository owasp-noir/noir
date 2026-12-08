require "../../../models/detector"
require "../../../models/code_locator"
require "../../../miniparsers/postgres_ddl_parser"

module Detector::Specification
  # Supabase exposes every table in an exposed schema over PostgREST at
  # `/rest/v1/<table>`, so the migration SQL *is* the API definition.
  #
  # `.sql` is a file class no other Noir detector opens, and `CREATE
  # TABLE` is the most universal statement in SQL — a Rails
  # `db/structure.sql`, a Flyway `V1__init.sql` or any schema dump would
  # match on content alone. The gate is therefore path-first, in two
  # tiers:
  #
  #   * under `supabase/`  -> `create table` is enough
  #   * under `migrations/` -> additionally requires a Supabase/PostgREST
  #     fingerprint, because that directory name belongs to every
  #     migration tool there is
  #
  # Bare PostgREST (a Postgres schema with no `supabase/` directory) is
  # deliberately not supported: PostgREST reads the live database and
  # adds no syntax of its own, so nothing in the file distinguishes a
  # schema served by PostgREST from any other schema.
  class Supabase < Detector
    # Registers every migration path in `CodeLocator`.
    # Memo safety: `applicable?` consults the path
    # (supabase/ and migrations/ gates), not just the basename.
    detector_for "supabase", idempotent: false, path_sensitive: true

    # `alter table` counts too: a migration that only adds a column is
    # still part of the schema, and dropping those would leave the
    # emitted params stuck at whatever the first migration declared.
    DDL_MARKER = /\bcreate\s+(?:global\s+|local\s+|temp(?:orary)?\s+|unlogged\s+)*table\b|\balter\s+table\b/i

    # Generic PostgreSQL RLS and policy statements are also used by private
    # schemas. Look for references to the platform in executable SQL.
    SUPABASE_FINGERPRINT = /\bauth\.(?:uid\s*\(|users\b)|\bstorage\.objects\b|\bpgrst\b/i

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)

      path = filename.gsub('\\', '/')

      if File.basename(path) == "config.toml"
        CodeLocator.instance.push(Noir::LocatorKeys::SUPABASE_CONFIG, filename)
        return true
      end

      return false unless content_matches?(file_contents, DDL_MARKER)
      unless supabase_directory?(path)
        return false unless content_matches?(file_contents, SUPABASE_FINGERPRINT)
        sql = Noir::PostgresDdlParser.mask(file_contents)
        return false unless content_matches?(sql, DDL_MARKER) && content_matches?(sql, SUPABASE_FINGERPRINT)
      end

      CodeLocator.instance.push(Noir::LocatorKeys::SUPABASE_MIGRATION, filename)
      true
    end

    def applicable?(filename : String) : Bool
      path = filename.gsub('\\', '/')

      return true if File.basename(path) == "config.toml" && supabase_directory?(path)
      return false unless path.ends_with?(".sql")

      scoped = strip_base(path)
      supabase_directory_scoped?(scoped) || scoped.includes?("/migrations/") || scoped.starts_with?("migrations/")
    end

    private def supabase_directory?(path : String) : Bool
      supabase_directory_scoped?(strip_base(path))
    end

    private def supabase_directory_scoped?(scoped : String) : Bool
      scoped.includes?("/supabase/") || scoped.starts_with?("supabase/")
    end

    # The gate is evaluated against the path *relative to the scan base*.
    # Otherwise wherever the project happens to sit on disk leaks into
    # detection — a checkout at `/src/supabase/myapp` or `/src/migrations/myapp`
    # would make every `.sql` under it look like a migration.
    private def strip_base(path : String) : String
      @base_paths.each do |base|
        normalized = base.gsub('\\', '/').rstrip('/')
        next if normalized.empty?
        prefix = "#{normalized}/"
        return path[prefix.size..] if path.starts_with?(prefix)
      end
      path
    end
  end
end
