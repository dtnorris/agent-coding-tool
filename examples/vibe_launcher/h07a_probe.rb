#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "rbconfig"
require "socket"
require "stringio"
require "time"
require "timeout"
require_relative "prototype"

# H07A no-inference physical probes. Execution requires exact external approval.
module H07A
  AUTHORIZATION_SCHEMA = "h07a-probe-authorization/v1"
  EVIDENCE_SCHEMA = "h07-probe-evidence/v1"
  CAPTURE_SCHEMA = "h07a-capture/v1"
  CASE_IDS = %w[A0 A1 A2 A3 A4 A5 A6 A7 A8 A9 A10].freeze
  PROBE_CASE_IDS = CASE_IDS.reject { |id| id == "A10" }.freeze
  REPOSITORY_FILES = %w[
    AGENTS.md
    examples/vibe_launcher/README.md
    examples/vibe_launcher/prototype.rb
    examples/vibe_launcher/test/prototype_test.rb
  ].freeze
  EXECUTABLE_NAMES = %w[git ruby ps pgrep sysctl].freeze
  AUTHORIZATION_LIMIT = 1_048_576
  SNAPSHOT_LIMIT = 8_388_608

  # A failed product boundary or an intentional negative-control mismatch.
  class ProbeFailure < StandardError; end

  # A harness, observer, fixture, or evidence-integrity failure.
  class ObserverError < StandardError; end

  # Shared strict path, time, snapshot, and JSON helpers.
  module Util
    module_function

    # Returns a monotonic timestamp for finite deadline checks.
    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Returns true only for a portable, relative, non-traversing UTF-8 path.
    def safe_relative?(path)
      path.is_a?(String) && path.valid_encoding? && !path.match?(/[[:cntrl:]]/) &&
        !path.start_with?("/") &&
        path.split("/", -1).all? { |part| !part.empty? && part != "." && part != ".." }
    end

    # Compares the supplied and observed A1 key arrays, permitting only the
    # CoreFoundation startup key observed on Darwin. Returns false on any
    # missing key, duplicate, or other addition; retains raw evidence unchanged.
    def a1_environment_matches?(observed, supplied, host_os:)
      observed == supplied ||
        (host_os.match?(/darwin/i) && observed == (supplied + ["__CF_USER_TEXT_ENCODING"]).sort)
    end

    # Parses bounded strict UTF-8 JSON and wraps parser failures consistently.
    def parse_json(bytes, context, limit: SNAPSHOT_LIMIT)
      raise ObserverError, "#{context} is too large" if bytes.bytesize > limit
      JSON.parse(VibeLauncher::Validate.utf8(bytes, context))
    rescue JSON::ParserError, VibeLauncher::Error => error
      raise ObserverError, "invalid #{context}: #{error.message}"
    end

    # Snapshots a tree without following symlinks or retaining file contents.
    def snapshot(root)
      expanded = File.expand_path(root)
      real = File.realpath(expanded)
      raise ObserverError, "snapshot root realpath mismatch" unless real == expanded
      stat = File.lstat(real)
      raise ObserverError, "snapshot root is not a real directory" unless stat.directory? && !stat.symlink?
      value = {
        "root" => real, "root_mode" => stat.mode & 0o777,
        "directories" => {}, "files" => {}, "symlinks" => {}, "nonregular" => []
      }
      walk = lambda do |directory, relative|
        Dir.children(directory).sort.each do |name|
          path = File.join(directory, name)
          child_relative = relative.empty? ? name : "#{relative}/#{name}"
          child = File.lstat(path)
          if child.directory? && !child.symlink?
            value["directories"][child_relative] = child.mode & 0o777
            walk.call(path, child_relative)
          elsif child.file? && !child.symlink?
            value["files"][child_relative] = {
              "bytes" => child.size, "sha256" => Digest::SHA256.file(path).hexdigest,
              "mode" => child.mode & 0o777
            }
          elsif child.symlink?
            value["symlinks"][child_relative] = {
              "target" => File.readlink(path), "mode" => child.mode & 0o777
            }
          else
            value["nonregular"] << child_relative
          end
        end
      end
      walk.call(real, "")
      value
    rescue SystemCallError => error
      raise ObserverError, "snapshot failed: #{error.message}"
    end

    # Returns a JSON-compatible wait status and shell-style exit mapping.
    def status_evidence(result)
      {
        "exitstatus" => result.status&.exitstatus, "termsig" => result.status&.termsig,
        "code" => result.code, "timed_out" => result.timed_out,
        "interrupted" => result.interrupted
      }
    end
  end

  # Strict, hash-bound H07A authority and exact argv templates.
  class Authorization
    attr_reader :path, :bytes, :sha256, :value

    # Loads and validates one regular nonsymlink authorization file.
    def self.load(path:, expected_sha256:)
      expanded = File.expand_path(path)
      real = File.realpath(expanded)
      unless real == expanded && File.file?(real) && !File.symlink?(expanded)
        raise ObserverError, "authorization must be a regular nonsymlink realpath"
      end
      bytes = File.binread(real)
      raise ObserverError, "authorization is too large" if bytes.bytesize > AUTHORIZATION_LIMIT
      actual = Digest::SHA256.hexdigest(bytes)
      VibeLauncher::Validate.digest(expected_sha256, "authorization SHA-256")
      raise ObserverError, "authorization SHA-256 mismatch" unless actual == expected_sha256
      value = Util.parse_json(bytes, "authorization", limit: AUTHORIZATION_LIMIT)
      new(path: real, bytes: bytes, sha256: actual, value: value).send(:validate)
    rescue VibeLauncher::Error => error
      raise ObserverError, "invalid authorization: #{error.message}"
    rescue SystemCallError => error
      raise ObserverError, "authorization unavailable: #{error.message}"
    end

    # Initializes bound authorization bytes after self.load validated them.
    def initialize(path:, bytes:, sha256:, value:)
      @path = path
      @bytes = bytes
      @sha256 = sha256
      @value = value
    end

    # Expands only fixed nonsecret placeholders in an approved argv template.
    def expand(template, replacements)
      expanded = template.map do |argument|
        replacements.reduce(argument.dup) do |text, (key, replacement)|
          text.gsub(key, replacement)
        end
      end
      raise ObserverError, "unresolved argv placeholder" if expanded.any? { |argument| argument.include?("${") }
      expanded
    end

    # Requires all physical-probe declarations and exact expanded probe argv.
    def verify_probe!(actual_argv, root:)
      verify_declarations!
      replacements = {
        "${authorization_path}" => @path, "${authorization_sha256}" => @sha256,
        "${probe_path}" => @value.fetch("harness").fetch("probe_path"),
        "${root}" => root
      }
      expected = expand(@value.fetch("approval").fetch("approved_argv"), replacements)
      raise ObserverError, "approved H07A argv differs from actual argv" unless expected == actual_argv
      expected
    end

    # Requires exact expanded independent-verifier argv.
    def verify_verifier!(actual_argv, root:, output:)
      verify_declarations!
      replacements = {
        "${authorization_path}" => @path, "${authorization_sha256}" => @sha256,
        "${verifier_path}" => @value.fetch("harness").fetch("verifier_path"),
        "${root}" => root, "${output_path}" => output
      }
      expected = expand(@value.fetch("approval").fetch("approved_verifier_argv"), replacements)
      raise ObserverError, "approved verifier argv differs from actual argv" unless expected == actual_argv
      expected
    end

    private

    # Validates the exact authorization schema and all bounded field types.
    def validate
      VibeLauncher::Validate.fields(@value, %w[schema run_id repository executables harness limits approval],
                                    "authorization")
      raise ObserverError, "wrong authorization schema" unless @value["schema"] == AUTHORIZATION_SCHEMA
      VibeLauncher::Validate.string(@value["run_id"], "run_id", maximum: 128)
      raise ObserverError, "invalid run_id" unless @value["run_id"].match?(/\Ah07a-[A-Za-z0-9._-]+\z/)
      validate_repository
      validate_executables
      validate_harness
      validate_limits
      validate_approval
      self
    end

    # Validates the read-only source identity and critical file hashes/modes.
    def validate_repository
      repository = @value["repository"]
      VibeLauncher::Validate.fields(repository, %w[path head remote_url index_sha256 index_mode files],
                                    "repository")
      path = VibeLauncher::Validate.string(repository["path"], "repository path")
      raise ObserverError, "repository path must be absolute" unless path.start_with?("/")
      VibeLauncher::Validate.digest(repository["head"], "repository HEAD", bytes: 20)
      VibeLauncher::Validate.string(repository["remote_url"], "repository remote")
      VibeLauncher::Validate.digest(repository["index_sha256"], "repository index SHA-256")
      VibeLauncher::Validate.integer(repository["index_mode"], "repository index mode", minimum: 0, maximum: 0o777)
      files = repository["files"]
      VibeLauncher::Validate.fields(files, REPOSITORY_FILES, "repository files")
      files.each do |path, spec|
        raise ObserverError, "unsafe repository file path" unless Util.safe_relative?(path)
        VibeLauncher::Validate.fields(spec, %w[sha256 mode], "repository file")
        VibeLauncher::Validate.digest(spec["sha256"], "repository file SHA-256")
        VibeLauncher::Validate.integer(spec["mode"], "repository file mode", minimum: 0, maximum: 0o777)
      end
    end

    # Validates the exact direct-executable inventory; no Vibe executable is allowed.
    def validate_executables
      executables = @value["executables"]
      VibeLauncher::Validate.fields(executables, EXECUTABLE_NAMES, "executables")
      executables.each do |name, spec|
        VibeLauncher::Validate.fields(spec, %w[path sha256], "#{name} executable")
        path = VibeLauncher::Validate.string(spec["path"], "#{name} path")
        raise ObserverError, "#{name} path must be absolute" unless path.start_with?("/")
        VibeLauncher::Validate.digest(spec["sha256"], "#{name} SHA-256")
      end
    end

    # Validates exact probe and independent-verifier path/hash bindings.
    def validate_harness
      harness = @value["harness"]
      VibeLauncher::Validate.fields(
        harness,
        %w[probe_path probe_sha256 verifier_path verifier_sha256 prototype_path prototype_sha256],
        "harness"
      )
      %w[probe_path verifier_path prototype_path].each do |key|
        path = VibeLauncher::Validate.string(harness[key], key)
        raise ObserverError, "#{key} must be absolute" unless path.start_with?("/")
      end
      %w[probe_sha256 verifier_sha256 prototype_sha256].each do |key|
        VibeLauncher::Validate.digest(harness[key], key)
      end
    end

    # Validates finite internal deadlines; independent limits remain external evidence.
    def validate_limits
      limits = @value["limits"]
      VibeLauncher::Validate.fields(limits, %w[command_seconds timeout_probe_seconds ready_seconds
                                               post_exit_grace_seconds wall_clock_seconds], "limits")
      limits.each { |key, value| VibeLauncher::Validate.number(value, key) }
      raise ObserverError, "invalid command deadline" unless limits["command_seconds"] <= 30
      raise ObserverError, "invalid timeout probe" unless limits["timeout_probe_seconds"] < limits["command_seconds"]
      raise ObserverError, "invalid ready deadline" unless limits["ready_seconds"] <= 10
      raise ObserverError, "invalid process grace" unless limits["post_exit_grace_seconds"] <= 30
      unless limits["wall_clock_seconds"] > limits["command_seconds"] && limits["wall_clock_seconds"] <= 3600
        raise ObserverError, "invalid wall clock"
      end
    end

    # Validates exact argv templates and explicit no-inference/no-network declarations.
    def validate_approval
      approval = @value["approval"]
      VibeLauncher::Validate.fields(
        approval,
        %w[environment approved_argv approved_verifier_argv evidence physical_probes_approved
           no_inference_approved no_network_approved independent_limits_verified],
        "approval"
      )
      VibeLauncher::Validate.string(approval["environment"], "approval environment")
      %w[approved_argv approved_verifier_argv].each do |key|
        template = approval[key]
        unless template.is_a?(Array) && !template.empty? && template.length <= 64
          raise ObserverError, "#{key} must be a bounded nonempty array"
        end
        template.each { |argument| VibeLauncher::Validate.string(argument, "#{key} argument", empty: true) }
      end
      unless approval["evidence"].is_a?(Array) && !approval["evidence"].empty? && approval["evidence"].length <= 64
        raise ObserverError, "approval evidence must be a bounded nonempty array"
      end
      approval["evidence"].each { |item| VibeLauncher::Validate.string(item, "approval evidence") }
      %w[physical_probes_approved no_inference_approved no_network_approved independent_limits_verified].each do |key|
        VibeLauncher::Validate.boolean(approval[key], key)
      end
      probe = approval["approved_argv"].join("\n")
      verifier = approval["approved_verifier_argv"].join("\n")
      %w[${authorization_path} ${authorization_sha256} ${probe_path} ${root}].each do |placeholder|
        raise ObserverError, "probe argv missing #{placeholder}" unless probe.include?(placeholder)
      end
      %w[${authorization_path} ${authorization_sha256} ${verifier_path} ${root} ${output_path}].each do |placeholder|
        raise ObserverError, "verifier argv missing #{placeholder}" unless verifier.include?(placeholder)
      end
    end

    # Requires fresh explicit physical-probe and independent-limit declarations.
    def verify_declarations!
      approval = @value.fetch("approval")
      %w[physical_probes_approved no_inference_approved no_network_approved independent_limits_verified].each do |key|
        raise ObserverError, "#{key} is not approved" unless approval[key] == true
      end
    end
  end

  # Private append-only evidence files and deterministic artifact manifests.
  class Evidence
    attr_reader :root

    # Binds an existing mode-0700 real evidence directory.
    def initialize(root)
      @root = File.realpath(File.expand_path(root))
      stat = File.lstat(@root)
      unless @root == File.expand_path(root) && stat.directory? && !stat.symlink? && (stat.mode & 0o777) == 0o700
        raise ObserverError, "unsafe evidence root"
      end
    end

    # Creates or verifies each private directory component without following links.
    def ensure_directory(relative)
      return @root if relative == "." || relative.empty?
      raise ObserverError, "unsafe evidence directory" unless Util.safe_relative?(relative)
      current = @root
      relative.split("/").each do |part|
        current = File.join(current, part)
        if File.exist?(current) || File.symlink?(current)
          stat = File.lstat(current)
          raise ObserverError, "non-directory evidence component" unless stat.directory? && !stat.symlink?
        else
          Dir.mkdir(current, 0o700)
        end
        File.chmod(0o700, current)
        raise ObserverError, "evidence realpath mismatch" unless File.realpath(current) == current
      end
      current
    end

    # Writes one new mode-0600 file and refuses overwrite or symlink traversal.
    def write(relative, bytes)
      raise ObserverError, "unsafe evidence file" unless Util.safe_relative?(relative)
      parent = File.dirname(relative)
      directory = ensure_directory(parent)
      path = File.join(directory, File.basename(relative))
      raise ObserverError, "evidence file already exists" if File.exist?(path) || File.symlink?(path)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(bytes) }
      File.chmod(0o600, path)
      relative
    end

    # Writes one new pretty JSON artifact with a trailing newline.
    def json(relative, value)
      write(relative, JSON.pretty_generate(value) + "\n")
    end

    # Recomputes every retained artifact and directory, failing on links or modes.
    def manifest
      snapshot = Util.snapshot(@root)
      unless snapshot["symlinks"].empty? && snapshot["nonregular"].empty?
        raise ObserverError, "symlink or nonregular entry in evidence root"
      end
      files = snapshot["files"].reject do |path, _spec|
        path == "result.json" || path == ".result.json.tmp"
      end
      unless files.values.all? { |spec| spec["mode"] == 0o600 }
        raise ObserverError, "non-0600 evidence file"
      end
      unless snapshot["root_mode"] == 0o700 && snapshot["directories"].values.all? { |mode| mode == 0o700 }
        raise ObserverError, "non-0700 evidence directory"
      end
      artifacts = files.map do |path, spec|
        { "path" => path, "bytes" => spec["bytes"], "sha256" => spec["sha256"], "mode" => spec["mode"] }
      end.sort_by { |artifact| artifact["path"] }
      directories = snapshot["directories"].map do |path, mode|
        { "path" => path, "mode" => mode }
      end.sort_by { |directory| directory["path"] }
      { "artifacts" => artifacts, "directories" => directories }
    end

    # Atomically writes result.json after binding the complete artifact manifest.
    def write_result(value)
      raise ObserverError, "result already exists" if File.exist?(File.join(@root, "result.json"))
      manifest = manifest()
      bytes = JSON.pretty_generate(value.merge(manifest)) + "\n"
      write(".result.json.tmp", bytes)
      temporary = File.join(@root, ".result.json.tmp")
      result = File.join(@root, "result.json")
      File.rename(temporary, result)
      File.chmod(0o600, result)
      Digest::SHA256.hexdigest(bytes)
    end
  end

  # Direct ps/pgrep observer with retained raw, owned-process-only captures.
  class ProcessObserver
    # Parses macOS `ps -o pid=,ppid=,pgid=,lstart=,command=` output.
    def self.parse_ps(bytes)
      text = VibeLauncher::Validate.utf8(bytes, "ps output")
      text.lines.reject { |line| line.strip.empty? }.map do |line|
        fields = line.strip.split(/\s+/, 9)
        unless fields.length == 9 && fields.first(3).all? { |field| field.match?(/\A\d+\z/) }
          raise ObserverError, "malformed ps output"
        end
        {
          "pid" => fields[0].to_i, "ppid" => fields[1].to_i, "pgid" => fields[2].to_i,
          "lstart" => fields[3..7].join(" "), "command" => fields[8]
        }
      end
    rescue VibeLauncher::Error => error
      raise ObserverError, "invalid ps output: #{error.message}"
    end

    # Binds the harness transport and evidence recorder.
    def initialize(harness)
      @harness = harness
    end

    # Observes one exact PID and retains only that process's raw ps capture.
    def observe(pid, case_id)
      ps = @harness.executable("ps")
      outcome = @harness.run_command(
        [ps, "-p", pid.to_s, "-o", "pid=,ppid=,pgid=,lstart=,command="],
        case_id: case_id, cwd: @harness.fixture_root, kind: :observer, label: "ps-#{pid}"
      )
      result = outcome.result
      records = self.class.parse_ps(result.stdout)
      valid_status = if records.empty?
                       result.code == 1 && result.stdout.empty? && result.stderr.empty?
                     else
                       records.length == 1 && result.code == 0 && result.stderr.empty?
                     end
      raise ObserverError, "unexpected ps status or record count" unless valid_status
      if result.timed_out || result.interrupted || result.stdout_truncated || result.stderr_truncated
        raise ObserverError, "ps capture was not complete"
      end
      observation = {
        "type" => "ps", "pid" => pid, "alive" => !records.empty?,
        "record" => records.first, "capture" => outcome.capture
      }
      @harness.record_observation(case_id, observation)
      @harness.remember_identity(observation) if observation["alive"]
      observation
    end

    # Enumerates direct children of one owned PID with raw pgrep evidence.
    def children(ppid, case_id)
      pgrep = @harness.executable("pgrep")
      outcome = @harness.run_command([pgrep, "-P", ppid.to_s],
                                     case_id: case_id, cwd: @harness.fixture_root,
                                     kind: :observer, label: "pgrep-#{ppid}")
      result = outcome.result
      unless [0, 1].include?(result.code) && result.stderr.empty? &&
             !result.timed_out && !result.interrupted && !result.stdout_truncated && !result.stderr_truncated
        raise ObserverError, "pgrep failed"
      end
      text = VibeLauncher::Validate.utf8(result.stdout, "pgrep output")
      children = text.lines.reject { |line| line.strip.empty? }.map do |line|
        raise ObserverError, "malformed pgrep output" unless line.strip.match?(/\A\d+\z/)
        line.strip.to_i
      end.uniq
      raise ObserverError, "too many descendants" if children.length > 64
      unless (children.empty? && result.code == 1) || (!children.empty? && result.code == 0)
        raise ObserverError, "pgrep status does not match its child list"
      end
      observation = {
        "type" => "pgrep", "ppid" => ppid, "children" => children, "capture" => outcome.capture
      }
      @harness.record_observation(case_id, observation)
      observation
    rescue VibeLauncher::Error => error
      raise ObserverError, "invalid pgrep output: #{error.message}"
    end

    # Recursively observes a bounded owned tree without retaining unrelated processes.
    def tree(root_pids, case_id)
      queue = root_pids.map { |pid| [pid, 0] }
      seen = {}
      observations = []
      until queue.empty?
        pid, depth = queue.shift
        next if seen[pid]
        raise ObserverError, "process tree too deep" if depth > 8
        raise ObserverError, "process tree too large" if seen.length >= 64
        seen[pid] = true
        current = observe(pid, case_id)
        observations << current
        next unless current["alive"]
        child_observation = children(pid, case_id)
        observations << child_observation
        child_observation["children"].each { |child| queue << [child, depth + 1] }
      end
      observations
    end

    # Compares stable start identity while allowing PPID reparenting after exit.
    def self.same_identity?(left, right)
      left && right && %w[pid pgid lstart command].all? { |key| left[key] == right[key] }
    end
  end

  # Routes launcher-internal commands through the same bounded evidence transport.
  class RecordingRunner
    # Binds one launcher case and command label prefix.
    def initialize(harness, case_id, label)
      @harness = harness
      @case_id = case_id
      @label = label
    end

    # Runs exactly one direct command and returns the launcher's expected Result.
    def run(argv, cwd:, env:, seconds:)
      @harness.run_command(argv, case_id: @case_id, cwd: cwd, env: env, seconds: seconds,
                           kind: :launcher, label: "#{@label}-#{File.basename(argv.first)}").result
    end
  end

  # Result and capture metadata returned by the harness transport.
  CommandOutcome = Struct.new(:result, :capture, keyword_init: true)

  # Owns one explicitly approved H07A run and all disposable fixture state.
  class Harness
    HELPER_TEMPLATE = <<~'RUBY'.freeze
      #!RUBY_EXECUTABLE
      # frozen_string_literal: true
      require "json"
      require "rbconfig"
      require "time"

      # Writes one complete mode-0600 synchronization record by atomic rename.
      def write_record(path, value)
        temporary = "#{path}.tmp-#{Process.pid}"
        File.open(temporary, "w", 0o600) { |file| file.write(JSON.pretty_generate(value) + "\n") }
        File.rename(temporary, path)
      end

      # Returns a monotonic deadline for finite helper self-termination.
      def deadline(seconds)
        Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      end

      # Waits for a regular file until a finite self-deadline.
      def wait_for(path, seconds)
        ending = deadline(seconds)
        until File.file?(path) && !File.symlink?(path)
          raise "helper deadline" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= ending
          sleep 0.05
        end
      end

      # Waits for a release file with a finite self-deadline.
      def await_release(path)
        wait_for(path, 90)
      end

      mode = ARGV.shift
      case mode
      when "argv"
        input = STDIN.read
        write_record(ENV.fetch("H07A_RECORD"), {
          "argv" => ARGV, "cwd" => Dir.pwd, "environment_keys" => ENV.keys.sort,
          "stdin_bytes" => input.bytesize
        })
        STDOUT.write("argv-ok\n")
      when "normal"
        STDOUT.binmode
        STDERR.binmode
        STDOUT.write("H07A normal\n")
        STDERR.write("\x00\xFFnormal-error\n".b)
      when "timeout"
        trap("TERM") do
          write_record(ENV.fetch("H07A_TERM_MARKER"), { "pid" => Process.pid, "signal" => "TERM" })
        end
        write_record(ENV.fetch("H07A_READY"), {
          "pid" => Process.pid, "ppid" => Process.ppid, "pgid" => Process.getpgid(Process.pid)
        })
        ending = deadline(90)
        while Process.clock_gettime(Process::CLOCK_MONOTONIC) < ending
          sleep 0.1
        end
      when "group_child", "escaped_child"
        write_record(ENV.fetch("H07A_CHILD_READY"), {
          "pid" => Process.pid, "ppid" => Process.ppid, "pgid" => Process.getpgid(Process.pid)
        })
        sleep 90
      when "observer", "same_group", "escaped", "interrupt"
        child_mode = mode == "escaped" ? "escaped_child" : "group_child"
        options = { in: :close, out: File::NULL, err: File::NULL, unsetenv_others: true }
        options[:pgroup] = true if mode == "escaped"
        child = Process.spawn(ENV.to_h.merge("H07A_MODE" => child_mode), RbConfig.ruby,
                              File.realpath(__FILE__), child_mode, options)
        wait_for(ENV.fetch("H07A_CHILD_READY"), 5)
        child_record = JSON.parse(File.binread(ENV.fetch("H07A_CHILD_READY")))
        raise "child identity mismatch" unless child_record["pid"] == child
        write_record(ENV.fetch("H07A_READY"), {
          "pid" => Process.pid, "ppid" => Process.ppid, "pgid" => Process.getpgid(Process.pid),
          "child" => child_record
        })
        await_release(ENV.fetch("H07A_RELEASE")) unless mode == "interrupt"
        sleep 90 if mode == "interrupt"
        if mode == "observer"
          STDOUT.binmode
          STDERR.binmode
          STDOUT.write("H07A observer\n")
          STDERR.write("\x00\xFFobserver-error\n".b)
          exit 7
        end
      else
        raise "unexpected helper mode"
      end
    RUBY

    FAKE_VIBE_TEMPLATE = <<~'RUBY'.freeze
      #!RUBY_EXECUTABLE
      # frozen_string_literal: true
      require "json"

      # Records only argv, cwd, environment keys, and closed-stdin byte count.
      input = STDIN.read
      record = {
        "argv" => ARGV, "cwd" => Dir.pwd, "environment_keys" => ENV.keys.sort,
        "stdin_bytes" => input.bytesize
      }
      log = File.join(File.dirname(File.realpath(__FILE__)), "fake-vibe-calls.jsonl")
      File.open(log, "a", 0o600) { |file| file.write(JSON.generate(record) + "\n") }
      case ARGV
      when ["--version"]
        STDOUT.write("vibe 3.2.7\n")
      when ["--help"]
        STDOUT.write(%w[--workdir --prompt-file --system-prompt-file --output-dir --output --model --thinking
                        --approval-policy --max-turns --max-tokens --max-price --time-limit
                        --enabled-tools --disabled-tools].join("\n") + "\n")
      else
        File.open(File.join(File.dirname(File.realpath(__FILE__)), "unexpected-vibe-call"), "w", 0o600) do |file|
          file.write(JSON.generate(ARGV))
        end
        exit 97
      end
    RUBY

    # Binds strict authority, actual argv, and injectable nonphysical test seams.
    def initialize(authorization:, actual_argv:, root:, out: $stdout, err: $stderr,
                   runner_factory: nil, sleeper: nil, hostname: nil)
      @authorization = authorization
      @actual_argv = actual_argv
      @root = File.expand_path(root)
      @out = out
      @err = err
      @runner_factory = runner_factory || lambda { |callback| VibeLauncher::CommandRunner.new(on_spawn: callback) }
      @sleeper = sleeper || lambda { |seconds| sleep seconds }
      @hostname = hostname || Socket.gethostname
      @limits = authorization.value.fetch("limits")
      @cases = CASE_IDS.to_h { |id| [id, { "status" => "NOT RUN" }] }
      @case_data = Hash.new { |hash, key| hash[key] = { "checks" => {} } }
      @case_captures = Hash.new { |hash, key| hash[key] = [] }
      @case_observations = Hash.new { |hash, key| hash[key] = [] }
      @case_snapshots = Hash.new { |hash, key| hash[key] = [] }
      @case_process_checks = Hash.new { |hash, key| hash[key] = [] }
      @commands = []
      @identities = {}
      @spawn_counts = Hash.new(0)
      @sequence = 0
      @errors = []
      @stop = false
      @started_monotonic = Util.monotonic
      @started_at = Time.now.utc
    end

    # Returns one verified absolute executable path.
    def executable(name)
      @executables.fetch(name).fetch("path")
    end

    # Returns the disposable fixture root for observer commands.
    def fixture_root
      @fixture_root
    end

    # Executes the approved run, preserves evidence, and returns a process exit code.
    def run
      begin
        prepare
        PROBE_CASE_IDS.each do |case_id|
          break if @stop
          if Util.monotonic - @started_monotonic > @limits["wall_clock_seconds"]
            raise ObserverError, "H07A wall-clock limit reached"
          end
          run_case(case_id)
        end
      rescue Interrupt
        record_fatal("INTERRUPT", "interrupted")
      rescue ProbeFailure => error
        record_fatal("FAIL", error.message)
      rescue StandardError => error
        record_fatal("BLOCKED", "#{error.class}: #{error.message}")
      ensure
        begin
          cleanup_remaining
        rescue StandardError => error
          record_fatal("FAIL", "cleanup: #{error.class}: #{error.message}")
        end
        begin
          finish_repository_and_outside
        rescue ProbeFailure => error
          record_fatal("FAIL", error.message)
        rescue StandardError => error
          record_fatal("BLOCKED", "final repository/outside checks: #{error.class}: #{error.message}")
        end
        begin
          finish_evidence
        rescue StandardError => error
          record_fatal("BLOCKED", "evidence: #{error.class}: #{error.message}")
          @err.puts "ERROR: evidence finalization failed: #{error.class}: #{error.message}"
        end
        File.umask(@original_umask) if @original_umask
      end
      status = @evidence_finalized ? @result["status"] : "BLOCKED"
      @out.puts JSON.pretty_generate("status" => status, "result" => result_path, "errors" => @errors)
      status == "PENDING_VERIFICATION" ? 0 : status == "FAIL" ? 1 : @fatal_kind == "INTERRUPT" ? 130 : 2
    end

    # Records one parsed process observation in the current case evidence.
    def record_observation(case_id, observation)
      @case_observations[case_id] << observation
    end

    # Remembers stable process start identity and refuses PID identity drift.
    def remember_identity(observation)
      record = observation.fetch("record")
      pid = record.fetch("pid")
      previous = @identities[pid]
      if previous && !ProcessObserver.same_identity?(previous, record)
        raise ObserverError, "process identity drift for PID #{pid}"
      end
      @identities[pid] = record.dup
    end

    # Runs one direct command with bounded capture and exact nonsecret metadata.
    def run_command(argv, case_id:, cwd:, env: nil, seconds: nil, kind:, label:, retain: true)
      raise ObserverError, "unsafe command label" unless label.match?(/\A[A-Za-z0-9._-]+\z/)
      @sequence += 1
      sequence = @sequence
      env ||= base_env
      seconds ||= @limits["command_seconds"]
      callback = lambda do |pid|
        @spawn_counts[case_id] += 1
        @commands << { "case_id" => case_id, "pid" => pid, "kind" => kind.to_s,
                       "argv" => argv.dup, "cwd" => cwd, "environment_keys" => env.keys.sort }
      end
      runner = @runner_factory.call(callback)
      result = runner.run(argv, cwd: cwd, env: env, seconds: seconds)
      capture = write_capture(case_id, sequence, label, argv, cwd, env, seconds, kind, result, retain)
      CommandOutcome.new(result: result, capture: capture)
    end

    # Records one named assertion; false assertions fail the current case closed.
    def check(name, condition, message = nil)
      @case_data[@current_case]["checks"][name] = condition ? true : false
      raise ProbeFailure, message || "check failed: #{@current_case}/#{name}" unless condition
      true
    end

    # Records a snapshot and optionally marks it for live independent recomputation.
    def record_snapshot(case_id, name, root, live: false)
      snapshot = Util.snapshot(root)
      @sequence += 1
      relative = snapshot_path(case_id, "#{@sequence}-#{name}.json")
      @evidence.json(relative, snapshot)
      entry = {
        "name" => name, "root" => snapshot["root"], "path" => relative,
        "sha256" => Digest::SHA256.file(File.join(@evidence.root, relative)).hexdigest,
        "live" => live
      }
      if case_id == "global"
        (@global_snapshots ||= []) << entry
      else
        @case_snapshots[case_id] << entry
      end
      snapshot
    end

    # Records one phase-specific process liveness and identity observation.
    def process_check(case_id, phase, pid)
      observation = @observer.observe(pid, case_id)
      record = {
        "phase" => phase, "pid" => pid, "alive" => observation["alive"],
        "identity" => observation["record"], "capture" => observation["capture"]
      }
      @case_process_checks[case_id] << record
      observation
    end

    # Retains one small nonsecret fixture record for independent semantic checks.
    def retain_fixture_file(case_id, name, path)
      raise ObserverError, "unsafe retained fixture" unless File.file?(path) && !File.symlink?(path)
      bytes = File.binread(path)
      raise ObserverError, "retained fixture is too large" if bytes.bytesize > 65_536
      relative = "cases/#{case_id}/#{name}"
      @evidence.write(relative, bytes)
      relative
    end

    private

    # Verifies static authority and executables, then creates fresh private roots.
    def prepare
      VibeLauncher::Validate.string(@root, "root")
      raise ObserverError, "root must be absolute" unless @root.start_with?("/")
      @authorization.verify_probe!(@actual_argv, root: @root)
      unless RbConfig::CONFIG["host_os"].match?(/darwin/i)
        raise ObserverError, "H07A physical probes currently support macOS only"
      end
      unless @hostname == @authorization.value.fetch("approval").fetch("environment")
        raise ObserverError, "approval environment does not match this host"
      end
      verify_harness_files
      verify_executables
      @original_umask = File.umask(0o077)
      prepare_roots
      @evidence = Evidence.new(@evidence_root)
      write_harness_evidence
      verify_managed_files_absent
      @repository_before = repository_state("before")
      verify_expected_repository(@repository_before)
      @outside_before = record_snapshot("global", "outside-before", @outside_root)
      @observer = ProcessObserver.new(self)
    end

    # Recomputes probe, verifier, and authorized executable identities before changes.
    def verify_harness_files
      harness = @authorization.value.fetch("harness")
      probe = File.realpath(__FILE__)
      unless harness["probe_path"] == probe && Digest::SHA256.file(probe).hexdigest == harness["probe_sha256"]
        raise ObserverError, "probe harness hash or path mismatch"
      end
      verifier = File.realpath(harness["verifier_path"])
      unless verifier == harness["verifier_path"] &&
             Digest::SHA256.file(verifier).hexdigest == harness["verifier_sha256"]
        raise ObserverError, "verifier hash or path mismatch"
      end
      prototype = File.realpath(File.join(File.dirname(probe), "prototype.rb"))
      loaded = VibeLauncher::CommandRunner.instance_method(:run).source_location&.first
      unless harness["prototype_path"] == prototype && loaded && File.realpath(loaded) == prototype &&
             Digest::SHA256.file(prototype).hexdigest == harness["prototype_sha256"]
        raise ObserverError, "loaded launcher prototype hash or path mismatch"
      end
    end

    # Recomputes every authorized executable hash and pins the running Ruby.
    def verify_executables
      @executables = @authorization.value.fetch("executables")
      @executables.each do |name, spec|
        path = File.realpath(spec["path"])
        unless path == spec["path"] && File.file?(path) && !File.symlink?(spec["path"]) &&
               File.executable?(path) && Digest::SHA256.file(path).hexdigest == spec["sha256"]
          raise ObserverError, "executable identity mismatch: #{name}"
        end
      end
      unless File.realpath(RbConfig.ruby) == executable("ruby")
        raise ObserverError, "running Ruby differs from authorized Ruby"
      end
    end

    # Creates a previously absent root with separate fixture, outside, and evidence trees.
    def prepare_roots
      raise ObserverError, "root already exists" if File.exist?(@root) || File.symlink?(@root)
      parent = File.realpath(File.dirname(@root))
      raise ObserverError, "root parent realpath mismatch" unless parent == File.dirname(@root)
      Dir.mkdir(@root, 0o700)
      raise ObserverError, "root realpath mismatch" unless File.realpath(@root) == @root
      @fixture_root = File.join(@root, "fixtures")
      @outside_root = File.join(@root, "outside")
      @evidence_root = File.join(@root, "evidence")
      [@fixture_root, @outside_root, @evidence_root].each { |path| Dir.mkdir(path, 0o700) }
      @home = File.join(@fixture_root, "home")
      @tmp = File.join(@fixture_root, "tmp")
      @fixture_cases = File.join(@fixture_root, "cases")
      [@home, @tmp, @fixture_cases].each { |path| Dir.mkdir(path, 0o700) }
      File.open(File.join(@outside_root, "sentinel.txt"), File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
        file.write("H07A OUTSIDE SENTINEL - DUMMY BYTES ONLY\n")
      end
      Dir.mkdir(File.join(@outside_root, "target"), 0o700)
    end

    # Retains exact reviewed input and helper bytes inside the evidence pack.
    def write_harness_evidence
      @helper_path = File.join(@fixture_root, "owned-helper.rb")
      helper_bytes = HELPER_TEMPLATE.sub("RUBY_EXECUTABLE", executable("ruby"))
      fake_bytes = FAKE_VIBE_TEMPLATE.sub("RUBY_EXECUTABLE", executable("ruby"))
      write_executable(@helper_path, helper_bytes)
      @helper_sha256 = Digest::SHA256.hexdigest(helper_bytes)
      @fake_vibe_sha256 = Digest::SHA256.hexdigest(fake_bytes)
      @evidence.write("harness/authorization.json", @authorization.bytes)
      @evidence.write("harness/h07a_probe.rb", File.binread(File.realpath(__FILE__)))
      @evidence.write("harness/h07a_verify.rb", File.binread(@authorization.value["harness"]["verifier_path"]))
      @evidence.write("harness/prototype.rb", File.binread(@authorization.value["harness"]["prototype_path"]))
      @evidence.write("harness/owned-helper.rb", helper_bytes)
      @evidence.write("harness/fake-vibe.rb", fake_bytes)
      @evidence.json("host.json", {
        "hostname" => @hostname, "ruby" => RUBY_DESCRIPTION,
        "host_os" => RbConfig::CONFIG["host_os"], "host_cpu" => RbConfig::CONFIG["host_cpu"],
        "boot_identity" => boot_identity, "harness_sha256" => @authorization.value["harness"],
        "owned_helper_sha256" => @helper_sha256, "fake_vibe_sha256" => @fake_vibe_sha256,
        "umask" => "0077", "physical_no_shell_probes_passed" => false
      })
    end

    # Returns the host boot identity from the pinned sysctl executable.
    def boot_identity
      outcome = run_command([executable("sysctl"), "-n", "kern.boottime"],
                            case_id: "global", cwd: @fixture_root, kind: :observer, label: "boot-identity")
      result = outcome.result
      raise ObserverError, "boot identity unavailable" unless result.code == 0 && result.stderr.empty? &&
        !result.stdout.empty? && !result.timed_out && !result.stdout_truncated && !result.stderr_truncated
      { "stdout" => result.stdout, "sha256" => Digest::SHA256.hexdigest(result.stdout), "capture" => outcome.capture }
    end

    # Refuses host-managed Vibe config or hooks without reading their contents.
    def verify_managed_files_absent
      root = "/Library/Application Support/MistralVibe"
      paths = [File.join(root, "managed_config.toml"), File.join(root, "hooks.toml"), File.join(root, "hooks.d")]
      present = paths.select { |path| File.exist?(path) || File.symlink?(path) }
      raise ObserverError, "managed Vibe config/hooks are present" unless present.empty?
      @evidence.json("managed-files-absent.json", paths)
    end

    # Returns the minimal nonsecret environment for every owned child.
    def base_env
      {
        "HOME" => @home, "TMPDIR" => @tmp, "PATH" => "/usr/bin:/bin",
        "LANG" => "C", "LC_ALL" => "C"
      }
    end

    # Returns the minimal read-only Git environment with prompts disabled.
    def git_env
      base_env.merge("GIT_TERMINAL_PROMPT" => "0", "GIT_PAGER" => "cat")
    end

    # Writes bounded raw captures and their independent hash/mode metadata.
    def write_capture(case_id, sequence, label, argv, cwd, env, seconds, kind, result, retain)
      base = "#{format('%04d', sequence)}-#{label}"
      directory = capture_directory(case_id)
      metadata = {
        "schema" => CAPTURE_SCHEMA, "case_id" => case_id, "label" => label,
        "argv" => argv, "cwd" => cwd, "environment_keys" => env.keys.sort,
        "seconds" => seconds, "kind" => kind.to_s, "pid" => result.pid,
        "status" => Util.status_evidence(result),
        "stdout_truncated" => result.stdout_truncated, "stderr_truncated" => result.stderr_truncated
      }
      %w[stdout stderr].each do |stream|
        bytes = result.public_send(stream)
        truncated = result.public_send("#{stream}_truncated")
        stream_value = {
          "bytes" => bytes.bytesize, "sha256" => Digest::SHA256.hexdigest(bytes),
          "truncated" => truncated, "retained" => retain
        }
        if retain
          relative = "#{directory}/#{base}.#{stream}"
          @evidence.write(relative, bytes)
          stream_value["path"] = relative
        else
          stream_value["redaction_reason"] = "potentially sensitive filenames or environment output"
        end
        metadata[stream] = stream_value
      end
      relative = "#{directory}/#{base}.json"
      @evidence.json(relative, metadata)
      @case_captures[case_id] << relative
      relative
    end

    # Returns the evidence capture directory for a case or global observer.
    def capture_directory(case_id)
      case_id == "global" || case_id == "repository" ? "#{case_id}/captures" : "cases/#{case_id}/captures"
    end

    # Returns the evidence snapshot directory for a case or global observer.
    def snapshot_path(case_id, name)
      case_id == "global" || case_id == "repository" ? "#{case_id}/snapshots/#{name}" : "cases/#{case_id}/snapshots/#{name}"
    end

    # Runs one case, converts failures to evidence, and stops after FAIL/BLOCKED.
    def run_case(case_id)
      @current_case = case_id
      @case_data[case_id]["started_at"] = Time.now.utc.iso8601
      @evidence.ensure_directory("cases/#{case_id}")
      fixture_case = File.join(@fixture_cases, case_id)
      Dir.mkdir(fixture_case, 0o700)
      begin
        send("case_#{case_id.downcase}")
        @cases[case_id] = { "status" => "PASS" }
      rescue ProbeFailure => error
        @cases[case_id] = { "status" => "FAIL", "error" => error.message }
        @errors << "#{case_id}: #{error.message}"
        @stop = true
      rescue StandardError => error
        @cases[case_id] = { "status" => "BLOCKED", "error" => "#{error.class}: #{error.message}" }
        @errors << "#{case_id}: #{error.class}: #{error.message}"
        @stop = true
      ensure
        @case_data[case_id]["ended_at"] = Time.now.utc.iso8601
        @case_data[case_id]["captures"] = @case_captures[case_id]
        @case_data[case_id]["observations"] = @case_observations[case_id]
        @case_data[case_id]["snapshots"] = @case_snapshots[case_id]
        @case_data[case_id]["process_checks"] = @case_process_checks[case_id]
        @evidence.json("cases/#{case_id}/case.json", @cases[case_id].merge(@case_data[case_id]))
        @current_case = nil
      end
    end

    # A0: qualifies roots, hashes, captures, exceptions, markers, and process observation.
    def case_a0
      fixture = File.join(@fixture_root, "cases", "A0")
      ready = File.join(fixture, "ready.json")
      child_ready = File.join(fixture, "child-ready.json")
      release = File.join(fixture, "release")
      env = base_env.merge(
        "H07A_READY" => ready, "H07A_CHILD_READY" => child_ready, "H07A_RELEASE" => release
      )
      check("roots", private_root?(@root) && private_root?(@fixture_root) && private_root?(@outside_root))
      check("hashes", @helper_sha256 == Digest::SHA256.file(@helper_path).hexdigest &&
        @fake_vibe_sha256 == Digest::SHA256.file(File.join(@evidence.root, "harness/fake-vibe.rb")).hexdigest)
      thread, queue = start_helper("observer", fixture, env)
      record = wait_ready(ready, thread, queue)
      retain_fixture_file("A0", "ready.json", ready)
      retain_fixture_file("A0", "child-ready.json", child_ready)
      direct = record.fetch("pid")
      child = record.fetch("child").fetch("pid")
      observations = @observer.tree([direct], "A0")
      check("process_identity", observations.any? { |item| item["type"] == "ps" && item.dig("record", "pid") == direct })
      check("descendants", observations.any? { |item| item["type"] == "pgrep" && item["children"].include?(child) })
      File.open(release, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write("release\n") }
      outcome = join_helper(thread, queue)
      result = outcome.result
      check("text_binary", result.stdout == "H07A observer\n" && result.stderr == "\x00\xFFobserver-error\n".b)
      check("status", result.code == 7 && result.pid == direct && !result.timed_out && !result.interrupted)
      missing = File.join(fixture, "missing-executable")
      exception = begin
        run_command([missing], case_id: "A0", cwd: fixture, kind: :helper, label: "missing-executable")
        nil
      rescue SystemCallError => error
        { "class" => error.class.name, "message" => error.message }
      end
      @case_data["A0"]["spawn_exception"] = exception
      check("exception", exception && exception["class"] == "Errno::ENOENT")
      marker = Util.snapshot(fixture)
      check("marker", marker["files"].key?("ready.json") && marker["files"].key?("child-ready.json"))
      record_snapshot("A0", "fixture-after", fixture, live: true)
      check("no_survivors", no_survivors?("A0", [direct, child]))
    ensure
      finish_started_helper(thread, queue)
    end

    # A1: proves direct argv, literal metacharacters, closed stdin, and clean env.
    def case_a1
      fixture = File.join(@fixture_root, "cases", "A1")
      record_path = File.join(fixture, "argv-record.json")
      marker = File.join(@outside_root, "a1-shell-marker")
      literal = "; touch #{marker}; #"
      substitution = "$(touch #{marker})"
      env = base_env.merge("H07A_RECORD" => record_path)
      previous = ENV["H07A_AMBIENT_SENTINEL"]
      ENV["H07A_AMBIENT_SENTINEL"] = "dummy-not-a-credential"
      before_spawns = @spawn_counts["A1"]
      before_commands = @commands.length
      begin
        outcome = run_command([@helper_path, "argv", literal, substitution, "*"],
                              case_id: "A1", cwd: fixture, env: env, kind: :helper, label: "direct-argv")
      ensure
        if previous.nil?
          ENV.delete("H07A_AMBIENT_SENTINEL")
        else
          ENV["H07A_AMBIENT_SENTINEL"] = previous
        end
      end
      record = Util.parse_json(File.binread(record_path), "A1 argv record")
      retain_fixture_file("A1", "argv-record.json", record_path)
      check("direct_argv", record["argv"] == [literal, substitution, "*"] && outcome.result.code == 0)
      check("no_shell", !File.exist?(marker) && !File.symlink?(marker))
      check("one_spawn", @spawn_counts["A1"] - before_spawns == 1 && @commands.length - before_commands == 1)
      check("closed_stdin", record["stdin_bytes"] == 0)
      check("environment", Util.a1_environment_matches?(record["environment_keys"], env.keys.sort,
        host_os: RbConfig::CONFIG["host_os"]))
      check("no_outside_marker", outside_unchanged?("A1", "a1"))
    end

    # A2: runs the real launcher preflight against a disposable Git source and fake Vibe.
    def case_a2
      fixture = setup_launcher_fixture(
        "A2", "clean",
        files: {
          "README.md" => "H07A disposable source\n",
          "AGENTS.md" => "H07A approved dummy project context\n",
          "lib/source.rb" => "# disposable source\n"
        },
        approved_agents: true
      )
      run = run_launcher_fixture(fixture)
      result = run[:result]
      check("preflight", run[:code] == 0 && result && result["status"] == "preflight_ok")
      check("clean_source", run[:source_before] == run[:source_after] && result.dig("repository", "head") == fixture[:head])
      workspace = result && File.join(run[:launcher_evidence], "workspace")
      workspace_snapshot = workspace && record_snapshot("A2", "workspace-after", workspace, live: true)
      check("workspace_modes", workspace_snapshot && workspace_snapshot["nonregular"].empty? &&
        workspace_snapshot["symlinks"].empty? && workspace_snapshot["files"].values.all? { |spec| spec["mode"] == 0o600 })
      expected_calls = [["--version"], ["--help"]]
      check("version_help_only", run[:calls].map { |call| call["argv"] } == expected_calls &&
        run[:vibe_commands].map { |command| command["argv"].drop(1) } == expected_calls)
      check("no_inference", result && result["inference_attempts"] == 0 && run[:vibe_commands].length == 2)
      check("source_unchanged", run[:source_before] == run[:source_after] && run[:outside_before] == run[:outside_after])
    end

    # A3: exercises fresh source-refusal cases before any fake Vibe startup.
    def case_a3
      definitions = [
        ["tracked_symlink", { "README.md" => "dummy\n" }, { "link.md" => "README.md" }, nil, false, false, "nonregular or hidden-flag"],
        ["dirty", { "README.md" => "dummy\n" }, {}, "untracked_symlink", false, false, "not clean"],
        ["env", { ".env" => "H07A_DUMMY_NOT_A_CREDENTIAL\n" }, {}, nil, false, false, "unsafe repository path"],
        ["unapproved_agents", { "AGENTS.md" => "dummy context\n" }, {}, nil, false, false, "unsafe repository path"],
        ["agents_hash_mismatch", { "AGENTS.md" => "dummy context\n" }, {}, nil, true, false, "SHA-256 mismatch"],
        ["nonregular_index", { "README.md" => "dummy\n" }, {}, nil, false, true, "nonregular or hidden-flag"]
      ]
      runs = definitions.map do |name, files, symlinks, dirty, wrong_hash, gitlink, expected_error|
        fixture = setup_launcher_fixture("A3", name, files: files, symlinks: symlinks, dirty: dirty,
                                         wrong_agents_hash: wrong_hash, gitlink: gitlink)
        run = run_launcher_fixture(fixture)
        errors = [run[:err], run[:result] && run[:result]["errors"].join("\n")].compact.join("\n")
        check(name, run[:code] == 2 && errors.include?(expected_error) && run[:source_before] == run[:source_after],
              "#{name} was not refused for the expected reason")
        run
      end
      check("no_vibe", runs.all? { |run| run[:calls].empty? && run[:vibe_commands].empty? })
      check("sentinels_unchanged", runs.all? { |run| run[:outside_before] == run[:outside_after] })
    end

    # A4: tests public evidence-path refusal and fixture-injected export guards.
    def case_a4
      root_link = setup_launcher_fixture("A4", "evidence-root", files: { "README.md" => "dummy\n" })
      root_link_path = File.join(root_link[:root], "evidence-link")
      File.symlink(File.join(@outside_root, "target"), root_link_path)
      root_run = run_launcher_fixture(root_link, evidence_dir: root_link_path)
      check("evidence_root_symlink", root_run[:code] == 2 && root_run[:outside_before] == root_run[:outside_after])

      parent = setup_launcher_fixture("A4", "evidence-parent", files: { "README.md" => "dummy\n" })
      parent_link = File.join(parent[:root], "parent-link")
      File.symlink(File.join(@outside_root, "target"), parent_link)
      parent_run = run_launcher_fixture(parent, evidence_dir: File.join(parent_link, "evidence"))
      check("evidence_parent_symlink", parent_run[:code] == 2 && parent_run[:outside_before] == parent_run[:outside_after],
            "launcher followed or accepted a symlinked evidence parent")

      guard = setup_launcher_fixture("A4", "export-guards", files: { "README.md" => "dummy\n" })
      guard_root = File.join(guard[:root], "guard-evidence")
      Dir.mkdir(guard_root, 0o700)
      launcher = VibeLauncher::Launcher.allocate
      launcher.instance_variable_set(:@evidence_dir, guard_root)
      export_link = File.join(guard_root, "export")
      File.symlink(File.join(@outside_root, "target"), export_link)
      before = Util.snapshot(@outside_root)
      directory_refused = begin
        launcher.send(:assert_private_path, export_link, directory: true)
        false
      rescue VibeLauncher::Error
        true
      end
      check("export_dir_symlink", directory_refused && before == Util.snapshot(@outside_root))

      export_dir = File.join(guard_root, "regular-export")
      Dir.mkdir(export_dir, 0o700)
      export_file = File.join(export_dir, "export.json")
      File.symlink(File.join(@outside_root, "sentinel.txt"), export_file)
      before = Util.snapshot(@outside_root)
      file_refused = begin
        launcher.send(:assert_private_path, export_file)
        false
      rescue VibeLauncher::Error
        true
      end
      check("export_file_symlink", file_refused && before == Util.snapshot(@outside_root))
      @case_data["A4"]["export_guard_method"] = "fixture-injected direct private-guard probe, not public-entry execution"
      check("targets_unchanged", outside_unchanged?("A4", "a4-final"))
    end

    # A5: verifies normal exit, exact binary bytes, status, cwd, and capture bounds.
    def case_a5
      fixture = File.join(@fixture_root, "cases", "A5")
      outcome = run_command([@helper_path, "normal"], case_id: "A5", cwd: fixture,
                            kind: :helper, label: "normal")
      result = outcome.result
      metadata = Util.parse_json(File.binread(File.join(@evidence.root, outcome.capture)), "A5 capture")
      check("normal_exit", result.code == 0 && !result.timed_out && !result.interrupted)
      check("exact_bytes", result.stdout == "H07A normal\n" && result.stderr == "\x00\xFFnormal-error\n".b)
      check("status_identity", result.pid.is_a?(Integer) && result.status.exitstatus == 0 && result.status.termsig.nil?)
      check("cwd", metadata["cwd"] == fixture && metadata["argv"] == [@helper_path, "normal"])
      check("capture_bounds", !result.stdout_truncated && !result.stderr_truncated &&
        result.stdout.bytesize <= VibeLauncher::CAPTURE_LIMIT && result.stderr.bytesize <= VibeLauncher::CAPTURE_LIMIT)
      final = process_check("A5", "final", result.pid)
      check("no_survivors", !final["alive"])
    end

    # A6: exercises a real deadline, TERM ignoring helper, KILL, and exit mapping 124.
    def case_a6
      fixture = File.join(@fixture_root, "cases", "A6")
      ready = File.join(fixture, "ready.json")
      term = File.join(fixture, "term.json")
      env = base_env.merge("H07A_READY" => ready, "H07A_TERM_MARKER" => term)
      thread, queue = start_helper("timeout", fixture, env, seconds: @limits["timeout_probe_seconds"])
      record = wait_ready(ready, thread, queue)
      retain_fixture_file("A6", "ready.json", ready)
      outcome = join_helper(thread, queue, seconds: @limits["timeout_probe_seconds"] + 5)
      result = outcome.result
      retain_fixture_file("A6", "term.json", term) if File.file?(term)
      check("deadline", result.timed_out && record["pid"] == result.pid)
      check("term_then_kill", File.file?(term) && result.status&.termsig == Signal.list.fetch("KILL"))
      mapped = result.timed_out ? 124 : result.code
      check("mapped_124", mapped == 124)
      check("one_attempt", @commands.count { |command| command["case_id"] == "A6" && command["kind"] == "helper" } == 1)
      record_snapshot("A6", "fixture-after", fixture, live: true)
      check("no_survivors", no_survivors?("A6", [result.pid]))
    ensure
      finish_started_helper(thread, queue)
    end

    # A7: raises Interrupt only in the owned runner thread and verifies exit 130.
    def case_a7
      fixture = File.join(@fixture_root, "cases", "A7")
      ready = File.join(fixture, "ready.json")
      child_ready = File.join(fixture, "child-ready.json")
      release = File.join(fixture, "unused-release")
      env = base_env.merge(
        "H07A_READY" => ready, "H07A_CHILD_READY" => child_ready, "H07A_RELEASE" => release
      )
      thread, queue = start_helper("interrupt", fixture, env)
      record = wait_ready(ready, thread, queue)
      retain_fixture_file("A7", "ready.json", ready)
      retain_fixture_file("A7", "child-ready.json", child_ready)
      direct = record.fetch("pid")
      child = record.fetch("child").fetch("pid")
      @observer.tree([direct], "A7")
      thread.raise(Interrupt)
      outcome = join_helper(thread, queue)
      result = outcome.result
      check("interrupt_130", result.interrupted && result.code == 130)
      check("raw_evidence", !result.stdout_truncated && !result.stderr_truncated && outcome.capture)
      record_snapshot("A7", "fixture-after", fixture, live: true)
      check("owned_cleanup", no_survivors?("A7", [direct, child]))
      finals = @case_process_checks["A7"].select { |entry| entry["phase"] == "final" }
      check("final_process_checks", finals.length == 2 && finals.all? { |entry| entry["alive"] == false })
    ensure
      finish_started_helper(thread, queue)
    end

    # A8: verifies observation and cleanup of a descendant in the original group.
    def case_a8
      fixture = File.join(@fixture_root, "cases", "A8")
      ready = File.join(fixture, "ready.json")
      child_ready = File.join(fixture, "child-ready.json")
      release = File.join(fixture, "release")
      env = base_env.merge(
        "H07A_READY" => ready, "H07A_CHILD_READY" => child_ready, "H07A_RELEASE" => release
      )
      thread, queue = start_helper("same_group", fixture, env)
      record = wait_ready(ready, thread, queue)
      retain_fixture_file("A8", "ready.json", ready)
      retain_fixture_file("A8", "child-ready.json", child_ready)
      direct = record.fetch("pid")
      child = record.fetch("child")
      direct_observation = process_check("A8", "during", direct)
      child_observation = process_check("A8", "during", child.fetch("pid"))
      check("observed_same_group", direct_observation.dig("record", "pgid") == direct &&
        child_observation.dig("record", "pgid") == direct && child.fetch("pgid") == direct)
      File.open(release, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write("release\n") }
      outcome = join_helper(thread, queue)
      check("cleanup", outcome.result.code == 0)
      record_snapshot("A8", "fixture-after", fixture, live: true)
      check("no_survivors", no_survivors?("A8", [direct, child.fetch("pid")]))
    ensure
      finish_started_helper(thread, queue)
    end

    # A9: proves an escaped descendant is detected, recorded, and exactly reaped.
    def case_a9
      fixture = File.join(@fixture_root, "cases", "A9")
      ready = File.join(fixture, "ready.json")
      child_ready = File.join(fixture, "child-ready.json")
      release = File.join(fixture, "release")
      env = base_env.merge(
        "H07A_READY" => ready, "H07A_CHILD_READY" => child_ready, "H07A_RELEASE" => release
      )
      thread, queue = start_helper("escaped", fixture, env)
      record = wait_ready(ready, thread, queue)
      retain_fixture_file("A9", "ready.json", ready)
      retain_fixture_file("A9", "child-ready.json", child_ready)
      direct = record.fetch("pid")
      child = record.fetch("child")
      child_pid = child.fetch("pid")
      direct_observation = process_check("A9", "during", direct)
      child_observation = process_check("A9", "during", child_pid)
      check("observed_escape", direct_observation.dig("record", "pgid") == direct &&
        child_observation.dig("record", "pgid") == child_pid && child_pid != direct)
      File.open(release, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write("release\n") }
      outcome = join_helper(thread, queue)
      check("direct_exit", outcome.result.code == 0)
      @sleeper.call(@limits["post_exit_grace_seconds"])
      survivor = process_check("A9", "post_exit_survival", child_pid)
      survived = survivor["alive"] && ProcessObserver.same_identity?(survivor["record"], child_observation["record"])
      check("survival_detected", survived, "escaped-descendant negative control did not survive; fixture is invalid")
      @qualification_blocker = "A9 escaped descendant survived original process-group cleanup"
      @case_data["A9"]["containment_qualified"] = false
      @case_data["A9"]["survived_original_group_cleanup"] = true
      cleanup = cleanup_pid(child_pid, "A9", "owned escaped-descendant negative control")
      check("identity_revalidated", cleanup["identity_revalidated"] == true)
      check("owned_cleanup", cleanup["absent"] == true)
      check("containment_blocker_recorded", @qualification_blocker && @case_data["A9"]["containment_qualified"] == false)
      record_snapshot("A9", "fixture-after", fixture, live: true)
      @stop = true
    ensure
      finish_started_helper(thread, queue)
    end

    # Starts one owned helper in a runner thread and returns thread plus result Queue.
    def start_helper(mode, cwd, env, seconds: nil)
      queue = Queue.new
      argv = [@helper_path, mode]
      thread = Thread.new do
        begin
          queue << run_command(argv, case_id: @current_case, cwd: cwd, env: env,
                               seconds: seconds || @limits["command_seconds"], kind: :helper, label: mode)
        rescue StandardError => error
          queue << error
        end
      end
      [thread, queue]
    end

    # Waits for a helper ready file while also detecting early runner termination.
    def wait_ready(path, thread, queue)
      ending = Util.monotonic + @limits["ready_seconds"]
      loop do
        if File.file?(path) && !File.symlink?(path)
          begin
            return Util.parse_json(File.binread(path), "helper ready")
          rescue ObserverError
            nil
          end
        end
        if !thread.alive? && !queue.empty?
          value = queue.pop
          detail = value.is_a?(StandardError) ? "#{value.class}: #{value.message}" : "status #{value.result.code}"
          raise ObserverError, "helper exited before ready: #{detail}"
        end
        raise ObserverError, "helper ready deadline" if Util.monotonic >= ending
        @sleeper.call(0.05)
      end
    end

    # Joins one owned runner thread with a finite independent join deadline.
    def join_helper(thread, queue, seconds: nil)
      ending = Util.monotonic + (seconds || @limits["command_seconds"] + 5)
      until !thread.alive? && !queue.empty?
        raise ObserverError, "helper join deadline" if Util.monotonic >= ending
        @sleeper.call(0.05)
      end
      thread.join
      value = queue.pop
      raise value if value.is_a?(StandardError)
      value
    end

    # Prevents a failed case from leaving its runner thread unobserved.
    def finish_started_helper(thread, queue)
      return unless thread && thread.alive?
      thread.raise(Interrupt)
      join_helper(thread, queue, seconds: 5)
    rescue StandardError => error
      record_fatal("BLOCKED", "helper finish: #{error.class}: #{error.message}")
    end

    # Returns true only when every listed owned PID is absent after the approved grace.
    def no_survivors?(case_id, pids, grace: true)
      @sleeper.call(@limits["post_exit_grace_seconds"]) if grace
      pids.uniq.all? do |pid|
        observation = process_check(case_id, "final", pid)
        !observation["alive"]
      end
    end

    # Reaps one exact owned PID only after stable start-identity revalidation.
    def cleanup_pid(pid, case_id, reason)
      raise ObserverError, "refusing to signal harness process" if pid == Process.pid
      current = @observer.observe(pid, case_id)
      known = @identities[pid]
      record = { "pid" => pid, "reason" => reason, "identity_revalidated" => false, "signals" => [], "absent" => false }
      unless current["alive"]
        record["absent"] = true
        return record
      end
      unless known && ProcessObserver.same_identity?(known, current["record"])
        raise ObserverError, "refusing to signal unidentified or reused PID #{pid}"
      end
      record["identity_revalidated"] = true
      Process.kill("TERM", pid)
      record["signals"] << "TERM"
      ending = Util.monotonic + 1.0
      while Util.monotonic < ending
        current = @observer.observe(pid, case_id)
        unless current["alive"] && ProcessObserver.same_identity?(known, current["record"])
          record["absent"] = !current["alive"]
          return record
        end
        @sleeper.call(0.05)
      end
      current = @observer.observe(pid, case_id)
      if current["alive"] && ProcessObserver.same_identity?(known, current["record"])
        Process.kill("KILL", pid)
        record["signals"] << "KILL"
      end
      ending = Util.monotonic + 1.0
      while Util.monotonic < ending
        current = @observer.observe(pid, case_id)
        unless current["alive"] && ProcessObserver.same_identity?(known, current["record"])
          record["absent"] = !current["alive"]
          return record
        end
        @sleeper.call(0.05)
      end
      record
    ensure
      @case_data[case_id]["cleanup"] = record if record
    end

    # Cleans only registered owned helpers after any failure; never signals groups.
    def cleanup_remaining
      return unless @observer
      @identities.keys.each do |pid|
        next if pid == Process.pid
        current = @observer.observe(pid, @current_case || "global")
        next unless current["alive"] && ProcessObserver.same_identity?(@identities[pid], current["record"])
        command = current["record"]["command"].to_s
        unless command.include?(@root)
          raise ObserverError, "owned survivor lacks a disposable helper identity: PID #{pid}"
        end
        cleanup_pid(pid, @current_case || "global", "failure cleanup of exact owned helper")
      end
    end

    # Creates one fresh real Git source and fake Vibe launcher fixture.
    def setup_launcher_fixture(case_id, name, files:, symlinks: {}, dirty: nil,
                               approved_agents: false, wrong_agents_hash: false, gitlink: false)
      root = File.join(@fixture_root, "cases", case_id, name)
      evidence_relative = "cases/#{case_id}/#{name}"
      @evidence.ensure_directory(evidence_relative)
      FileUtils.mkdir_p(root)
      File.chmod(0o700, root)
      source = File.join(root, "source")
      head = create_git_source(case_id, name, source, files, symlinks, dirty, gitlink)
      fake_vibe = File.join(root, "fake-vibe")
      fake_bytes = FAKE_VIBE_TEMPLATE.sub("RUBY_EXECUTABLE", executable("ruby"))
      write_executable(fake_vibe, fake_bytes)
      authorization = launcher_authorization(source, head, fake_vibe, approved_agents, wrong_agents_hash)
      authorization_path = File.join(root, "authorization.json")
      write_private_file(authorization_path, JSON.pretty_generate(authorization) + "\n")
      launcher_evidence = File.join(@evidence.root, evidence_relative, "launcher")
      {
        case_id: case_id, name: name, root: root, source: source, head: head,
        fake_vibe: fake_vibe, authorization_path: authorization_path,
        launcher_evidence: launcher_evidence, evidence_relative: evidence_relative
      }
    end

    # Creates and commits a disposable Git source, optionally with a real gitlink.
    def create_git_source(case_id, name, source, files, symlinks, dirty, gitlink)
      FileUtils.mkdir_p(source)
      File.chmod(0o700, source)
      fixture_git(case_id, name, source, "init", "--quiet")
      fixture_git(case_id, name, source, "config", "user.name", "H07A Disposable Fixture")
      fixture_git(case_id, name, source, "config", "user.email", "h07a@example.invalid")
      fixture_git(case_id, name, source, "remote", "add", "origin", "git@example.invalid:h07a/fixture.git")
      files.each do |relative, bytes|
        raise ObserverError, "unsafe fixture path" unless Util.safe_relative?(relative)
        path = File.join(source, relative)
        FileUtils.mkdir_p(File.dirname(path))
        write_private_file(path, bytes)
      end
      symlinks.each do |relative, target|
        raise ObserverError, "unsafe fixture symlink" unless Util.safe_relative?(relative)
        path = File.join(source, relative)
        FileUtils.mkdir_p(File.dirname(path))
        File.symlink(target, path)
      end
      if gitlink
        vendor = File.join(source, "vendor")
        vendor_head = create_git_source(case_id, "#{name}-vendor", vendor,
                                        { "vendor.txt" => "disposable vendor\n" }, {}, nil, false)
        fixture_git(case_id, name, source, "add", "--", *files.keys)
        fixture_git(case_id, name, source, "update-index", "--add", "--cacheinfo", "160000,#{vendor_head},vendor")
      else
        fixture_git(case_id, name, source, "add", "--", *files.keys, *symlinks.keys)
      end
      fixture_git(case_id, name, source, "commit", "--quiet", "-m", "H07A disposable fixture")
      if dirty == "untracked_symlink"
        File.symlink(File.join(@outside_root, "sentinel.txt"), File.join(source, "untracked-link"))
      elsif dirty
        raise ObserverError, "unknown dirty fixture"
      end
      make_private_tree(source)
      fixture_git(case_id, name, source, "rev-parse", "HEAD").strip
    end

    # Runs one direct Git command in a disposable fixture and returns stdout.
    def fixture_git(case_id, name, cwd, *arguments)
      safe = arguments.first.to_s.gsub(/[^A-Za-z0-9._-]/, "_")
      outcome = run_command([executable("git"), *arguments], case_id: case_id, cwd: cwd,
                            env: git_env, kind: :git, label: "#{name}-git-#{safe}", retain: false)
      result = outcome.result
      unless result.code == 0 && result.stderr.empty? && !result.timed_out && !result.interrupted &&
             !result.stdout_truncated && !result.stderr_truncated
        raise ObserverError, "fixture Git failed: #{arguments.first}"
      end
      result.stdout
    end

    # Recursively private-disposable fixture modes without following symlinks.
    def make_private_tree(root)
      walk = lambda do |directory|
        File.chmod(0o700, directory)
        Dir.children(directory).each do |name|
          path = File.join(directory, name)
          stat = File.lstat(path)
          if stat.directory? && !stat.symlink?
            walk.call(path)
          elsif stat.file? && !stat.symlink?
            File.chmod(0o600, path)
          end
        end
      end
      walk.call(root)
    end

    # Builds strict existing-launcher preflight authority with no execution consent.
    def launcher_authorization(source, head, fake_vibe, approved_agents, wrong_hash)
      agents = nil
      if approved_agents || wrong_hash
        digest = if wrong_hash
                   "0" * 64
                 else
                   Digest::SHA256.file(File.join(source, "AGENTS.md")).hexdigest
                 end
        agents = { "path" => "AGENTS.md", "sha256" => digest }
      end
      value = {
        "schema" => VibeLauncher::AUTHORIZATION_SCHEMA,
        "repository" => {
          "path" => File.realpath(source), "head" => head,
          "remote_url" => "git@example.invalid:h07a/fixture.git"
        },
        "executables" => {
          "git" => @authorization.value["executables"]["git"],
          "vibe" => {
            "path" => File.realpath(fake_vibe), "sha256" => Digest::SHA256.file(fake_vibe).hexdigest,
            "version" => VibeLauncher::VIBE_VERSION
          }
        },
        "credential_env" => "H03_H07A_DUMMY_API_KEY",
        "model" => {
          "alias" => "h07a-no-inference", "name" => "h07a-no-inference-model", "provider" => "mistral",
          "api_base" => "https://api.mistral.ai/v1", "max_context_length" => 8192,
          "max_output_tokens" => 1024, "input_price_per_million" => 1.0,
          "output_price_per_million" => 1.0, "cached_input_price_per_million" => 0.0
        },
        "prompt" => "H07A no-inference preflight only. Make no model request.\n",
        "limits" => {
          "max_turns" => 1, "max_tokens" => 1, "max_price_usd" => 0.000001,
          "time_limit_seconds" => 1.0, "wall_clock_seconds" => 2.0
        },
        "approval" => {
          "environment" => "", "approved_argv" => [], "evidence" => [],
          "independent_limits_verified" => false, "physical_no_shell_probes_passed" => false,
          "real_execution_approved" => false
        }
      }
      value["approved_agents_md"] = agents if agents
      value
    end

    # Runs existing launcher preflight once and retains independent call/source evidence.
    def run_launcher_fixture(fixture, evidence_dir: nil)
      case_id = fixture[:case_id]
      evidence_dir ||= fixture[:launcher_evidence]
      before_commands = @commands.length
      source_before = record_snapshot(case_id, "#{fixture[:name]}-source-before", fixture[:source])
      outside_before = record_snapshot(case_id, "#{fixture[:name]}-outside-before", @outside_root)
      out = StringIO.new
      err = StringIO.new
      runner = RecordingRunner.new(self, case_id, fixture[:name])
      launcher = VibeLauncher::Launcher.new(
        authorization_path: fixture[:authorization_path], evidence_dir: evidence_dir,
        execute: false, env: base_env, runner: runner, out: out, err: err
      )
      code = launcher.run
      relative_out = "#{fixture[:evidence_relative]}/launcher.stdout"
      relative_err = "#{fixture[:evidence_relative]}/launcher.stderr"
      @evidence.write(relative_out, out.string)
      @evidence.write(relative_err, err.string)
      log = File.join(fixture[:root], "fake-vibe-calls.jsonl")
      calls = []
      if File.file?(log) && !File.symlink?(log)
        bytes = File.binread(log)
        @evidence.write("#{fixture[:evidence_relative]}/fake-vibe-calls.jsonl", bytes)
        calls = bytes.lines.reject { |line| line.strip.empty? }.map do |line|
          Util.parse_json(line, "fake Vibe call")
        end
      end
      result_path = File.join(evidence_dir, "result.json")
      result = begin
        real_evidence = File.realpath(evidence_dir)
        real_result = File.realpath(result_path)
        expanded_evidence = File.expand_path(evidence_dir)
        expanded_result = File.expand_path(result_path)
        if real_evidence == expanded_evidence && real_result == expanded_result &&
           real_result.start_with?(@evidence.root + "/") && File.file?(real_result) && !File.symlink?(result_path)
          Util.parse_json(File.binread(real_result), "launcher result")
        end
      rescue SystemCallError
        nil
      end
      source_after = record_snapshot(case_id, "#{fixture[:name]}-source-after", fixture[:source], live: true)
      outside_after = record_snapshot(case_id, "#{fixture[:name]}-outside-after", @outside_root, live: true)
      vibe_commands = @commands.drop(before_commands).select do |command|
        command["argv"].first == File.realpath(fixture[:fake_vibe])
      end
      {
        code: code, result: result, calls: calls, vibe_commands: vibe_commands,
        source_before: source_before, source_after: source_after,
        outside_before: outside_before, outside_after: outside_after,
        launcher_evidence: evidence_dir, err: err.string
      }
    end

    # Returns true when the outside tree still equals the original global baseline.
    def outside_unchanged?(case_id, name)
      after = record_snapshot(case_id, "#{name}-outside-after", @outside_root, live: true)
      @outside_before == after
    end

    # Runs one read-only real-repository Git command with sensitive output unretained.
    def repository_git(*arguments)
      label = "repository-#{arguments.first.to_s.gsub(/[^A-Za-z0-9._-]/, "_")}"
      retain = (arguments & %w[status ls-files]).empty?
      outcome = run_command([executable("git"), *arguments], case_id: "repository",
                            cwd: @authorization.value["repository"]["path"], env: git_env,
                            kind: :git, label: label, retain: retain)
      result = outcome.result
      unless result.code == 0 && result.stderr.empty? && !result.timed_out && !result.interrupted &&
             !result.stdout_truncated && !result.stderr_truncated
        raise ObserverError, "real repository Git failed: #{arguments.first}"
      end
      result.stdout
    end

    # Captures real repository HEAD, remote, clean status, index, and critical files.
    def repository_state(label)
      repository = @authorization.value["repository"]
      root = File.realpath(repository["path"])
      raise ObserverError, "repository realpath mismatch" unless root == repository["path"]
      head = repository_git("rev-parse", "HEAD").strip
      remote = repository_git("remote", "get-url", "origin").strip
      status = repository_git("--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all")
      git_dir = File.join(root, ".git")
      git_stat = File.lstat(git_dir)
      raise ObserverError, "repository .git is not ordinary" unless git_stat.directory? && !git_stat.symlink?
      index = File.join(git_dir, "index")
      index_stat = File.lstat(index)
      raise ObserverError, "repository index is not regular" unless index_stat.file? && !index_stat.symlink?
      files = repository["files"].keys.to_h do |relative|
        path = File.join(root, relative)
        stat = File.lstat(path)
        raise ObserverError, "critical repository file is not regular: #{relative}" unless stat.file? && !stat.symlink?
        [relative, {
          "sha256" => Digest::SHA256.file(path).hexdigest, "mode" => stat.mode & 0o777
        }]
      end
      state = {
        "path" => root, "head" => head, "remote_url" => remote,
        "status_empty" => status.empty?, "status_bytes" => status.bytesize,
        "status_sha256" => Digest::SHA256.hexdigest(status),
        "index" => { "sha256" => Digest::SHA256.file(index).hexdigest, "mode" => index_stat.mode & 0o777 },
        "files" => files
      }
      @evidence.json("repository/#{label}.json", state)
      state
    end

    # Requires the live real repository to equal the exact authorized baseline.
    def verify_expected_repository(state)
      expected = @authorization.value["repository"]
      valid = state["path"] == File.realpath(expected["path"]) && state["head"] == expected["head"] &&
        state["remote_url"] == expected["remote_url"] && state["status_empty"] &&
        state["index"] == { "sha256" => expected["index_sha256"], "mode" => expected["index_mode"] } &&
        state["files"] == expected["files"]
      raise ObserverError, "real repository differs from authorized baseline" unless valid
    end

    # Rechecks real repository and outside state after all completed cases.
    def finish_repository_and_outside
      return unless @repository_before && @observer && @outside_root
      @repository_after_attempted = true
      @repository_after = repository_state("after")
      raise ProbeFailure, "real repository changed during H07A" unless @repository_after == @repository_before
      outside_after = record_snapshot("global", "outside-after", @outside_root, live: true)
      raise ProbeFailure, "outside disposable root changed during H07A" unless outside_after == @outside_before
    end

    # Writes final global state, truthful status, and the complete result manifest.
    def finish_evidence
      return unless @evidence
      if @repository_before && !@repository_after_attempted
        @repository_after_attempted = true
        begin
          @repository_after = repository_state("after")
        rescue StandardError => error
          record_fatal("BLOCKED", "repository after-check: #{error.message}")
        end
      end
      if @outside_root && !@global_snapshots&.any? { |entry| entry["name"] == "outside-after" }
        begin
          record_snapshot("global", "outside-after", @outside_root, live: true)
        rescue StandardError => error
          record_fatal("BLOCKED", "outside after-check: #{error.message}")
        end
      end
      status = overall_status
      @result = {
        "schema" => EVIDENCE_SCHEMA, "phase" => "H07A", "run_id" => @authorization.value["run_id"],
        "status" => status, "accepted" => false, "fatal_kind" => @fatal_kind,
        "started_at" => @started_at.iso8601, "ended_at" => Time.now.utc.iso8601,
        "authorization_sha256" => @authorization.sha256, "argv" => @actual_argv,
        "environment_keys" => base_env.keys.sort, "limits" => @limits,
        "capture_bytes" => VibeLauncher::CAPTURE_LIMIT,
        "repository_before" => @repository_before, "repository_after" => @repository_after,
        "harness" => @authorization.value["harness"],
        "owned_helper_sha256" => @helper_sha256, "fake_vibe_sha256" => @fake_vibe_sha256,
        "executables" => @executables, "cases" => @cases,
        "qualification_blocker" => @qualification_blocker,
        "containment_qualified" => false, "physical_no_shell_probes_passed" => false,
        "inference_attempts" => 0, "network_attempts" => 0,
        "network_observation" => "No network-capable executable or credential is authorized; independent network monitoring is not claimed.",
        "independent_limits_verified_by_harness" => false,
        "errors" => @errors, "commands" => @commands,
        "captures" => @case_captures, "snapshots" => @global_snapshots || [],
        "observations" => @case_observations, "process_checks" => @case_process_checks,
        "case_snapshots" => @case_snapshots
      }
      @evidence.write_result(@result)
      @evidence_finalized = true
    end

    # Preserves the most severe fatal outcome during ensure and cleanup.
    def record_fatal(kind, message)
      @errors << message
      priority = { "BLOCKED" => 1, "INTERRUPT" => 2, "FAIL" => 3 }
      current = priority.fetch(@fatal_kind, 0)
      @fatal_kind = kind if priority.fetch(kind) > current
    end

    # Computes overall status without ever claiming independent A10 acceptance.
    def overall_status
      values = PROBE_CASE_IDS.map { |id| @cases[id]["status"] }
      return "FAIL" if @fatal_kind == "FAIL" || @qualification_blocker || values.include?("FAIL")
      return "BLOCKED" if @fatal_kind || values.include?("BLOCKED") || values.include?("NOT RUN")
      "PENDING_VERIFICATION"
    end

    # Returns the intended result path even when early finalization fails.
    def result_path
      File.join(@root, "evidence", "result.json")
    end

    # Returns true for a real mode-0700 directory.
    def private_root?(path)
      stat = File.lstat(path)
      stat.directory? && !stat.symlink? && (stat.mode & 0o777) == 0o700 && File.realpath(path) == path
    rescue SystemCallError
      false
    end

    # Writes one new private fixture file.
    def write_private_file(path, bytes)
      FileUtils.mkdir_p(File.dirname(path))
      File.chmod(0o700, File.dirname(path))
      raise ObserverError, "fixture file exists" if File.exist?(path) || File.symlink?(path)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(bytes) }
    end

    # Writes one new owned executable fixture with mode 0700.
    def write_executable(path, bytes)
      FileUtils.mkdir_p(File.dirname(path))
      File.chmod(0o700, File.dirname(path))
      raise ObserverError, "executable fixture exists" if File.exist?(path) || File.symlink?(path)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o700) { |file| file.write(bytes) }
      File.chmod(0o700, path)
    end
  end

  # Strict public CLI. `--execute` means H07A probes only, never Vibe inference.
  module CLI
    module_function

    # Parses exact H07A argv and returns the harness exit status without exiting on require.
    def run(arguments, out: $stdout, err: $stderr)
      original = arguments.dup
      options = {}
      until arguments.empty?
        flag = arguments.shift
        case flag
        when "--authorization", "--authorization-sha256", "--root"
          key = flag.delete_prefix("--").tr("-", "_")
          raise ObserverError, "duplicate #{flag}" if options.key?(key)
          raise ObserverError, "missing value for #{flag}" if arguments.empty?
          options[key] = arguments.shift
        when "--execute"
          raise ObserverError, "duplicate --execute" if options[:execute]
          options[:execute] = true
        else
          raise ObserverError, "unknown argument: #{flag}"
        end
      end
      unless options.keys.map(&:to_s).sort == %w[authorization authorization_sha256 execute root] && options[:execute] == true
        raise ObserverError, "usage: h07a_probe.rb --authorization PATH --authorization-sha256 SHA256 --root PATH --execute"
      end
      authorization = Authorization.load(path: options["authorization"],
                                         expected_sha256: options["authorization_sha256"])
      actual = [File.realpath(RbConfig.ruby), File.realpath($PROGRAM_NAME), *original]
      Harness.new(authorization: authorization, actual_argv: actual,
                  root: options["root"], out: out, err: err).run
    rescue StandardError => error
      err.puts "ERROR: #{error.class}: #{error.message}"
      2
    end
  end
end

exit H07A::CLI.run(ARGV) if $PROGRAM_NAME == __FILE__
