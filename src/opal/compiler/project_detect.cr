require "../platform"
require "../workspace/project"

module Opal::Compiler
  # Native toolchain discovery for `Workspace::Project` via the `crystal` CLI.
  #
  # Kept outside `src/opal/workspace/project.cr` so the semantic core stays
  # subprocess-free.
  module ProjectDetect
    # Queries the `crystal` executable (`crystal env`, `crystal --version`).
    # Falls back to `lib` only when no compiler is found. Runs in *root*,
    # so a version manager picks that project's Crystal (`.tool-versions`).
    # Both commands run at once (13–15 ms each). Not cached per executable:
    # `crystal` may be a version manager's shim that picks a Crystal per
    # directory.
    def self.detect(root : String, crystal : String = ENV["CRYSTAL"]? || "crystal") : Workspace::Project
      env_run = start(crystal, ["env", "CRYSTAL_PATH", "CRYSTAL_VERSION"], root)
      version_run = start(crystal, ["--version"], root)
      env = finish(env_run).try(&.lines) || [] of String
      path = (env[0]? || "lib").split(Process::PATH_DELIMITER, remove_empty: true)
      version = env[1]?.presence
      triple = finish(version_run).try { |text| text[/Default target: (\S+)/, 1]? } || Platform.default_triple
      stdlib = path.map { |p| File.expand_path(p, root) }.find { |p| File.file?(File.join(p, "prelude.cr")) }
      Workspace::Log.info { "project #{root}: crystal #{version || "?"} target #{triple} stdlib #{stdlib || "not found"}" }
      # regex/engine.cr selects PCRE2 only when this legacy switch is
      # absent or empty. Do not expose host values to the interpreter.
      absent = Set(String).new
      absent << "USE_PCRE1" unless ENV.has_key?("USE_PCRE1")
      Workspace::Project.new(root, path, stdlib, version, triple, absent_stdlib_env: absent)
    end

    # Starts *cmd*; `finish` reads its output (small enough for the pipe
    # buffer, so several can run before any is read).
    private def self.start(cmd : String, args : Array(String), dir : String) : Process?
      dir = Dir.current unless Dir.exists?(dir)
      Process.new(cmd, args, output: Process::Redirect::Pipe, error: Process::Redirect::Close, chdir: dir)
    rescue File::NotFoundError | IO::Error
      nil
    end

    private def self.finish(process : Process?) : String?
      process = process || return nil
      text = process.output.gets_to_end
      process.wait.success? ? text : nil
    rescue IO::Error
      nil
    end
  end
end

# Native extension preserving `Workspace::Project.detect` when the compiler
# layer is loaded.
class Opal::Workspace::Project
  def self.detect(root : String, crystal : String = ENV["CRYSTAL"]? || "crystal") : Project
    Opal::Compiler::ProjectDetect.detect(root, crystal)
  end
end
