#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "json"
require "rbconfig"
require "socket"
require "time"

# Independent, read-only H07A evidence verification. No launcher code is loaded.
module H07AVerify
  SCHEMA = "h07a-verification/v1"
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
  RESULT_FIELDS = %w[
    schema phase run_id status accepted fatal_kind started_at ended_at authorization_sha256 argv
    environment_keys limits capture_bytes repository_before repository_after harness
    owned_helper_sha256 fake_vibe_sha256 executables cases qualification_blocker
    containment_qualified physical_no_shell_probes_passed inference_attempts network_attempts
    network_observation independent_limits_verified_by_harness errors commands captures snapshots
    observations process_checks case_snapshots artifacts directories
  ].freeze
  AUTHORIZATION_LIMIT = 1_048_576
  CAPTURE_LIMIT = 1_048_576
  JSON_LIMIT = 16_777_216
  EMPTY_SHA256 = Digest::SHA256.hexdigest("".b).freeze

  class Error < StandardError; end
  class PendingLive < StandardError; end

  # Strict independent parsers and filesystem snapshots.
  module Util
    module_function

    def fields(value, required, context, optional: [])
      raise Error, "#{context} must be an object" unless value.is_a?(Hash)
      expected = required + optional
      unless (value.keys - expected).empty? && (required - value.keys).empty?
        raise Error, "#{context} has missing or unknown fields"
      end
      value
    end

    def string(value, context, maximum: 4096, empty: false)
      unless value.is_a?(String) && value.valid_encoding? && value.bytesize <= maximum &&
             (empty || !value.empty?) && !value.match?(/[[:cntrl:]]/)
        raise Error, "invalid #{context}"
      end
      value
    end

    def integer(value, context, minimum: 0, maximum: 2**31 - 1)
      unless value.is_a?(Integer) && value >= minimum && value <= maximum
        raise Error, "invalid #{context}"
      end
      value
    end

    def number(value, context)
      raise Error, "invalid #{context}" unless value.is_a?(Numeric) && value.finite? && value.positive?
      value
    end

    def boolean(value, context)
      raise Error, "invalid #{context}" unless value == true || value == false
      value
    end

    def digest(value, context, bytes: 32)
      unless value.is_a?(String) && value.match?(/\A[0-9a-f]{#{bytes * 2}}\z/)
        raise Error, "invalid #{context}"
      end
      value
    end

    def safe_relative?(path)
      path.is_a?(String) && path.valid_encoding? && !path.match?(/[[:cntrl:]]/) &&
        !path.start_with?("/") &&
        path.split("/", -1).all? { |part| !part.empty? && part != "." && part != ".." }
    end

    def real_file(path, limit: JSON_LIMIT)
      expanded = File.expand_path(path)
      real = File.realpath(expanded)
      unless real == expanded && File.file?(real) && !File.symlink?(expanded)
        raise Error, "not a regular nonsymlink realpath: #{expanded}"
      end
      raise Error, "file is too large: #{expanded}" if File.size(real) > limit
      File.binread(real)
    rescue SystemCallError => error
      raise Error, "unavailable file #{expanded}: #{error.message}"
    end

    def json(path, limit: JSON_LIMIT)
      bytes = real_file(path, limit: limit)
      text = bytes.dup.force_encoding(Encoding::UTF_8)
      raise Error, "invalid UTF-8: #{path}" unless text.valid_encoding?
      JSON.parse(text)
    rescue JSON::ParserError => error
      raise Error, "invalid JSON #{path}: #{error.message}"
    end

    def snapshot(root)
      expanded = File.expand_path(root)
      real = File.realpath(expanded)
      raise Error, "snapshot root realpath mismatch" unless real == expanded
      stat = File.lstat(real)
      unless stat.directory? && !stat.symlink?
        raise Error, "snapshot root is not a real directory"
      end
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
      raise Error, "snapshot failed for #{expanded}: #{error.message}"
    end

    def parse_ps(bytes)
      text = bytes.dup.force_encoding(Encoding::UTF_8)
      raise Error, "invalid ps UTF-8" unless text.valid_encoding?
      text.lines.reject { |line| line.strip.empty? }.map do |line|
        fields = line.strip.split(/\s+/, 9)
        unless fields.length == 9 && fields.first(3).all? { |field| field.match?(/\A\d+\z/) }
          raise Error, "malformed ps output"
        end
        {
          "pid" => fields[0].to_i, "ppid" => fields[1].to_i, "pgid" => fields[2].to_i,
          "lstart" => fields[3..7].join(" "), "command" => fields[8]
        }
      end
    end

    def expand(template, replacements)
      expanded = template.map do |argument|
        replacements.reduce(argument.dup) { |text, (key, value)| text.gsub(key, value) }
      end
      raise Error, "unresolved argv placeholder" if expanded.any? { |argument| argument.include?("${") }
      expanded
    end

    def canonical(value)
      JSON.generate(value)
    end
  end

  # Exact hash-bound authority and argv templates, implemented independently.
  class Authority
    attr_reader :path, :bytes, :sha256, :value, :verifier_argv

    def initialize(path:, expected_sha256:, actual_argv:, root:, output:)
      @path = File.realpath(File.expand_path(path))
      unless @path == File.expand_path(path) && File.file?(@path) && !File.symlink?(File.expand_path(path))
        raise Error, "authorization must be a regular nonsymlink realpath"
      end
      @bytes = Util.real_file(@path, limit: AUTHORIZATION_LIMIT)
      @sha256 = Digest::SHA256.hexdigest(@bytes)
      Util.digest(expected_sha256, "authorization SHA-256")
      raise Error, "authorization SHA-256 mismatch" unless @sha256 == expected_sha256
      @value = JSON.parse(@bytes.dup.force_encoding(Encoding::UTF_8))
      validate
      verify_verifier_argv(actual_argv, root, output)
      @verifier_argv = actual_argv.dup
    rescue JSON::ParserError, SystemCallError => error
      raise Error, "invalid authorization: #{error.message}"
    end

    def probe_argv(actual, root)
      replacements = {
        "${authorization_path}" => @path, "${authorization_sha256}" => @sha256,
        "${probe_path}" => @value.fetch("harness").fetch("probe_path"), "${root}" => root
      }
      expected = Util.expand(@value.fetch("approval").fetch("approved_argv"), replacements)
      raise Error, "recorded probe argv differs from approved argv" unless expected == actual
      expected
    end

    private

    def validate
      Util.fields(@value, %w[schema run_id repository executables harness limits approval], "authorization")
      raise Error, "wrong authorization schema" unless @value["schema"] == AUTHORIZATION_SCHEMA
      Util.string(@value["run_id"], "run_id", maximum: 128)
      raise Error, "invalid run_id" unless @value["run_id"].match?(/\Ah07a-[A-Za-z0-9._-]+\z/)
      validate_repository
      validate_executables
      validate_harness
      validate_limits
      validate_approval
    end

    def validate_repository
      repository = @value["repository"]
      Util.fields(repository, %w[path head remote_url index_sha256 index_mode files], "repository")
      Util.string(repository["path"], "repository path")
      raise Error, "repository path must be absolute" unless repository["path"].start_with?("/")
      Util.digest(repository["head"], "repository HEAD", bytes: 20)
      Util.string(repository["remote_url"], "repository remote")
      Util.digest(repository["index_sha256"], "repository index SHA-256")
      Util.integer(repository["index_mode"], "repository index mode", maximum: 0o777)
      Util.fields(repository["files"], REPOSITORY_FILES, "repository files")
      repository["files"].each do |path, spec|
        raise Error, "unsafe repository file path" unless Util.safe_relative?(path)
        Util.fields(spec, %w[sha256 mode], "repository file")
        Util.digest(spec["sha256"], "repository file SHA-256")
        Util.integer(spec["mode"], "repository file mode", maximum: 0o777)
      end
    end

    def validate_executables
      executables = @value["executables"]
      Util.fields(executables, EXECUTABLE_NAMES, "executables")
      executables.each do |name, spec|
        Util.fields(spec, %w[path sha256], "#{name} executable")
        Util.string(spec["path"], "#{name} path")
        raise Error, "#{name} path must be absolute" unless spec["path"].start_with?("/")
        Util.digest(spec["sha256"], "#{name} SHA-256")
      end
    end

    def validate_harness
      harness = @value["harness"]
      Util.fields(harness, %w[probe_path probe_sha256 verifier_path verifier_sha256
                              prototype_path prototype_sha256], "harness")
      %w[probe_path verifier_path prototype_path].each do |key|
        Util.string(harness[key], key)
        raise Error, "#{key} must be absolute" unless harness[key].start_with?("/")
      end
      %w[probe_sha256 verifier_sha256 prototype_sha256].each do |key|
        Util.digest(harness[key], key)
      end
    end

    def validate_limits
      limits = @value["limits"]
      Util.fields(limits, %w[command_seconds timeout_probe_seconds ready_seconds
                             post_exit_grace_seconds wall_clock_seconds], "limits")
      limits.each { |key, value| Util.number(value, key) }
      raise Error, "invalid limits" unless limits["command_seconds"] <= 30 &&
        limits["timeout_probe_seconds"] < limits["command_seconds"] && limits["ready_seconds"] <= 10 &&
        limits["post_exit_grace_seconds"] <= 30 && limits["wall_clock_seconds"] > limits["command_seconds"] &&
        limits["wall_clock_seconds"] <= 3600
    end

    def validate_approval
      approval = @value["approval"]
      Util.fields(approval, %w[environment approved_argv approved_verifier_argv evidence
                               physical_probes_approved no_inference_approved no_network_approved
                               independent_limits_verified], "approval")
      Util.string(approval["environment"], "approval environment")
      %w[approved_argv approved_verifier_argv].each do |key|
        template = approval[key]
        unless template.is_a?(Array) && !template.empty? && template.length <= 64
          raise Error, "#{key} must be a bounded nonempty array"
        end
        template.each { |argument| Util.string(argument, "#{key} argument", empty: true) }
      end
      unless approval["evidence"].is_a?(Array) && !approval["evidence"].empty? && approval["evidence"].length <= 64
        raise Error, "invalid approval evidence"
      end
      approval["evidence"].each { |item| Util.string(item, "approval evidence") }
      probe = approval["approved_argv"].join("\n")
      verifier = approval["approved_verifier_argv"].join("\n")
      %w[${authorization_path} ${authorization_sha256} ${probe_path} ${root}].each do |placeholder|
        raise Error, "probe argv missing #{placeholder}" unless probe.include?(placeholder)
      end
      %w[${authorization_path} ${authorization_sha256} ${verifier_path} ${root} ${output_path}].each do |placeholder|
        raise Error, "verifier argv missing #{placeholder}" unless verifier.include?(placeholder)
      end
      %w[physical_probes_approved no_inference_approved no_network_approved independent_limits_verified].each do |key|
        raise Error, "#{key} is not approved" unless approval[key] == true
      end
    end

    def verify_verifier_argv(actual, root, output)
      replacements = {
        "${authorization_path}" => @path, "${authorization_sha256}" => @sha256,
        "${verifier_path}" => @value.fetch("harness").fetch("verifier_path"),
        "${root}" => root, "${output_path}" => output
      }
      expected = Util.expand(@value.fetch("approval").fetch("approved_verifier_argv"), replacements)
      raise Error, "approved verifier argv differs from actual argv" unless expected == actual
      unless actual.first == @value.fetch("executables").fetch("ruby").fetch("path")
        raise Error, "verifier Ruby differs from authorized Ruby"
      end
    end
  end

  # Recomputes internal evidence, then separately attempts external/live checks.
  class Verification
    attr_reader :report_value

    def initialize(authority:, root:, evidence:, report:, verifier_path:)
      @authority = authority
      @auth = authority.value
      @root = root
      @evidence = evidence
      @report = report
      @verifier_path = verifier_path
      @errors = []
      @pending = []
      @live_checks = 0
      @capture_metadata = {}
      @captures_by_path = {}
      @observations_by_capture = {}
      @snapshots = {}
      @result_sha256 = nil
      @internal_pass = false
    end

    def run
      begin
        verify_internal
        @internal_pass = true
      rescue StandardError => error
        @errors << "#{error.class}: #{error.message}"
      end
      if @errors.empty?
        begin
          verify_external_and_live
        rescue PendingLive => error
          @pending << error.message
        rescue StandardError => error
          @errors << "live verification: #{error.class}: #{error.message}"
        end
      end
      write_report
      return 1 unless @errors.empty?
      @pending.empty? ? 0 : 2
    end

    private

    def evidence_path(relative)
      raise Error, "unsafe evidence path" unless Util.safe_relative?(relative)
      File.join(@evidence, relative)
    end

    def read_json_artifact(relative, limit: JSON_LIMIT)
      Util.json(evidence_path(relative), limit: limit)
    end

    def verify_internal
      result_path = File.join(@evidence, "result.json")
      result_bytes = Util.real_file(result_path)
      @result_sha256 = Digest::SHA256.hexdigest(result_bytes)
      @result = JSON.parse(result_bytes.dup.force_encoding(Encoding::UTF_8))
      Util.fields(@result, RESULT_FIELDS, "result")
      raise Error, "wrong evidence schema" unless @result["schema"] == EVIDENCE_SCHEMA && @result["phase"] == "H07A"
      raise Error, "run ID mismatch" unless @result["run_id"] == @auth["run_id"]
      raise Error, "authorization binding mismatch" unless @result["authorization_sha256"] == @authority.sha256
      @authority.probe_argv(@result["argv"], @root)
      raise Error, "harness binding mismatch" unless @result["harness"] == @auth["harness"]
      raise Error, "executable binding mismatch" unless @result["executables"] == @auth["executables"]
      raise Error, "limit binding mismatch" unless @result["limits"] == @auth["limits"]
      unless @result["capture_bytes"] == CAPTURE_LIMIT &&
             @result["environment_keys"] == %w[HOME LANG LC_ALL PATH TMPDIR]
        raise Error, "capture limit or environment-key binding mismatch"
      end
      unless @result["errors"].is_a?(Array) && @result["errors"].all? { |error| error.is_a?(String) }
        raise Error, "invalid result errors"
      end
      unless @result["qualification_blocker"].nil?
        Util.string(@result["qualification_blocker"], "qualification blocker")
      end
      raise Error, "harness claimed acceptance" unless @result["accepted"] == false &&
        @result["containment_qualified"] == false && @result["physical_no_shell_probes_passed"] == false &&
        @result["independent_limits_verified_by_harness"] == false
      raise Error, "inference or network attempt recorded" unless @result["inference_attempts"] == 0 &&
        @result["network_attempts"] == 0
      Util.string(@result["network_observation"], "network observation")
      started = Time.iso8601(Util.string(@result["started_at"], "started_at"))
      ended = Time.iso8601(Util.string(@result["ended_at"], "ended_at"))
      raise Error, "invalid result timestamps" unless ended >= started
      unless @result["fatal_kind"].nil? || %w[BLOCKED INTERRUPT FAIL].include?(@result["fatal_kind"])
        raise Error, "invalid fatal_kind"
      end
      verify_manifest
      verify_harness_artifacts
      verify_repository
      verify_cases
      verify_commands_and_captures
      verify_observations
      verify_snapshots
      verify_recorded_status
    rescue JSON::ParserError, ArgumentError => error
      raise Error, "invalid result JSON: #{error.message}"
    end

    def verify_manifest
      snapshot = Util.snapshot(@evidence)
      unless snapshot["root_mode"] == 0o700 && snapshot["directories"].values.all? { |mode| mode == 0o700 }
        raise Error, "non-0700 evidence directory"
      end
      unless snapshot["symlinks"].empty? && snapshot["nonregular"].empty?
        raise Error, "symlink or nonregular evidence entry"
      end
      unless snapshot["files"].values.all? { |spec| spec["mode"] == 0o600 }
        raise Error, "non-0600 evidence file"
      end
      raise Error, "temporary result file remains" if snapshot["files"].key?(".result.json.tmp")
      files = snapshot["files"].reject { |path, _spec| path == "result.json" }
      artifacts = files.map do |path, spec|
        raise Error, "unsafe artifact path" unless Util.safe_relative?(path)
        { "path" => path, "bytes" => spec["bytes"], "sha256" => spec["sha256"], "mode" => spec["mode"] }
      end.sort_by { |artifact| artifact["path"] }
      directories = snapshot["directories"].map do |path, mode|
        raise Error, "unsafe directory path" unless Util.safe_relative?(path)
        { "path" => path, "mode" => mode }
      end.sort_by { |directory| directory["path"] }
      [artifacts, directories].each do |entries|
        paths = entries.map { |entry| entry["path"] }
        raise Error, "duplicate manifest path" unless paths.length == paths.uniq.length
      end
      raise Error, "artifact manifest mismatch" unless artifacts == @result["artifacts"]
      raise Error, "directory manifest mismatch" unless directories == @result["directories"]
      @manifest_paths = files.keys
    end

    def require_artifact(relative)
      raise Error, "missing artifact: #{relative}" unless @manifest_paths.include?(relative)
      relative
    end

    def verify_harness_artifacts
      harness = @auth["harness"]
      raise Error, "retained authorization differs" unless Util.real_file(evidence_path(require_artifact("harness/authorization.json"))) == @authority.bytes
      {
        "harness/h07a_probe.rb" => harness["probe_sha256"],
        "harness/h07a_verify.rb" => harness["verifier_sha256"],
        "harness/prototype.rb" => harness["prototype_sha256"],
        "harness/owned-helper.rb" => @result["owned_helper_sha256"],
        "harness/fake-vibe.rb" => @result["fake_vibe_sha256"]
      }.each do |relative, expected|
        Util.digest(expected, relative)
        actual = Digest::SHA256.hexdigest(Util.real_file(evidence_path(require_artifact(relative))))
        raise Error, "retained hash mismatch: #{relative}" unless actual == expected
      end
      current_verifier = Digest::SHA256.hexdigest(Util.real_file(@verifier_path))
      raise Error, "running verifier hash mismatch" unless current_verifier == harness["verifier_sha256"]
      host = read_json_artifact(require_artifact("host.json"))
      Util.fields(host, %w[hostname ruby host_os host_cpu boot_identity harness_sha256
                           owned_helper_sha256 fake_vibe_sha256 umask physical_no_shell_probes_passed], "host")
      raise Error, "host approval mismatch" unless host["hostname"] == @auth["approval"]["environment"]
      raise Error, "host harness mismatch" unless host["harness_sha256"] == harness &&
        host["owned_helper_sha256"] == @result["owned_helper_sha256"] &&
        host["fake_vibe_sha256"] == @result["fake_vibe_sha256"]
      raise Error, "host mode or qualification claim mismatch" unless host["umask"] == "0077" &&
        host["physical_no_shell_probes_passed"] == false
      managed = read_json_artifact(require_artifact("managed-files-absent.json"))
      expected = ["/Library/Application Support/MistralVibe/managed_config.toml",
                  "/Library/Application Support/MistralVibe/hooks.toml",
                  "/Library/Application Support/MistralVibe/hooks.d"]
      raise Error, "managed-file evidence mismatch" unless managed == expected
    end

    def validate_repository_state(state, context)
      Util.fields(state, %w[path head remote_url status_empty status_bytes status_sha256 index files], context)
      expected = @auth["repository"]
      valid = state["path"] == expected["path"] && state["head"] == expected["head"] &&
        state["remote_url"] == expected["remote_url"] && state["status_empty"] == true &&
        state["status_bytes"] == 0 && state["status_sha256"] == EMPTY_SHA256 &&
        state["index"] == { "sha256" => expected["index_sha256"], "mode" => expected["index_mode"] } &&
        state["files"] == expected["files"]
      raise Error, "#{context} differs from authorized clean baseline" unless valid
      state
    end

    def verify_repository
      before = validate_repository_state(@result["repository_before"], "repository before")
      after = validate_repository_state(@result["repository_after"], "repository after")
      raise Error, "repository before/after differ" unless before == after
      raise Error, "retained repository before mismatch" unless read_json_artifact(require_artifact("repository/before.json")) == before
      raise Error, "retained repository after mismatch" unless read_json_artifact(require_artifact("repository/after.json")) == after
    end

    def verify_cases
      cases = @result["cases"]
      Util.fields(cases, CASE_IDS, "cases")
      CASE_IDS.each do |id|
        Util.fields(cases[id], %w[status], "case #{id}", optional: %w[error])
        unless ["PASS", "FAIL", "BLOCKED", "NOT RUN"].include?(cases[id]["status"])
          raise Error, "invalid case status: #{id}"
        end
      end
      raise Error, "harness performed A10" unless cases["A10"] == { "status" => "NOT RUN" }
      PROBE_CASE_IDS.each do |id|
        relative = "cases/#{id}/case.json"
        if cases[id]["status"] == "NOT RUN"
          raise Error, "NOT RUN case has case.json: #{id}" if @manifest_paths.include?(relative)
          next
        end
        document = read_json_artifact(require_artifact(relative))
        Util.fields(document, %w[status started_at ended_at checks captures observations snapshots process_checks],
                    "case #{id}", optional: %w[error containment_qualified survived_original_group_cleanup
                                               cleanup spawn_exception export_guard_method])
        raise Error, "case status mismatch: #{id}" unless document["status"] == cases[id]["status"]
        raise Error, "case error mismatch: #{id}" unless document["error"] == cases[id]["error"]
        case_started = Time.iso8601(Util.string(document["started_at"], "case started_at"))
        case_ended = Time.iso8601(Util.string(document["ended_at"], "case ended_at"))
        raise Error, "invalid case timestamps: #{id}" unless case_ended >= case_started
        unless document["checks"].is_a?(Hash) && !document["checks"].empty? &&
               document["checks"].values.all? { |value| value == true || value == false }
          raise Error, "invalid case checks: #{id}"
        end
        if cases[id]["status"] == "PASS" && document["checks"].values.any? { |value| value != true }
          raise Error, "PASS case has false check: #{id}"
        end
        {
          "captures" => @result["captures"][id] || [],
          "observations" => @result["observations"][id] || [],
          "snapshots" => @result["case_snapshots"][id] || [],
          "process_checks" => @result["process_checks"][id] || []
        }.each do |key, expected|
          raise Error, "case #{key} mismatch: #{id}" unless document[key] == expected
        end
        verify_a1(document) if id == "A1" && cases[id]["status"] == "PASS"
        verify_a9(document) if id == "A9" && cases[id]["status"] == "PASS"
      end
    end

    # Independently checks A1's retained environment record against its sole
    # recorded spawn and the fixed allowlist. Raises Error on missing or
    # unexpected keys (except the observed Darwin CoreFoundation startup key).
    def verify_a1(document)
      expected = %w[H07A_RECORD HOME LANG LC_ALL PATH TMPDIR]
      commands = @result["commands"].select { |command| command["case_id"] == "A1" }
      unless commands.length == 1 && commands.first["environment_keys"] == expected &&
             document["checks"]["environment"] == true
        raise Error, "A1 supplied environment mismatch"
      end
      record = read_json_artifact(require_artifact("cases/A1/argv-record.json"))
      host = read_json_artifact(require_artifact("host.json"))
      observed = record["environment_keys"]
      darwin = host["host_os"].is_a?(String) && host["host_os"].match?(/darwin/i)
      unless observed == expected || (darwin && observed == (expected + ["__CF_USER_TEXT_ENCODING"]).sort)
        raise Error, "A1 observed environment mismatch"
      end
    end

    def verify_a9(document)
      blocker = @result["qualification_blocker"]
      unless blocker.is_a?(String) && !blocker.empty? && document["containment_qualified"] == false &&
             document["survived_original_group_cleanup"] == true
        raise Error, "A9 qualification blocker was not retained"
      end
      cleanup = document["cleanup"]
      unless cleanup.is_a?(Hash) && cleanup["identity_revalidated"] == true && cleanup["absent"] == true
        raise Error, "A9 exact owned-helper cleanup was not proven"
      end
      %w[identity_revalidated owned_cleanup containment_blocker_recorded survival_detected].each do |name|
        raise Error, "A9 missing check: #{name}" unless document["checks"][name] == true
      end
    end

    def verify_recorded_status
      values = PROBE_CASE_IDS.map { |id| @result["cases"][id]["status"] }
      expected = if @result["fatal_kind"] == "FAIL" || @result["qualification_blocker"] || values.include?("FAIL")
                   "FAIL"
                 elsif @result["fatal_kind"] || values.include?("BLOCKED") || values.include?("NOT RUN")
                   "BLOCKED"
                 else
                   "PENDING_VERIFICATION"
                 end
      raise Error, "overall status does not match case evidence" unless @result["status"] == expected
    end

    def capture_directory(case_id)
      case_id == "global" || case_id == "repository" ? "#{case_id}/captures" : "cases/#{case_id}/captures"
    end

    def verify_commands_and_captures
      commands = @result["commands"]
      raise Error, "commands must be an array" unless commands.is_a?(Array)
      commands.each do |command|
        Util.fields(command, %w[case_id pid kind argv cwd environment_keys], "command")
      end
      metadata_paths = @manifest_paths.select do |path|
        path.include?("/captures/") && path.end_with?(".json")
      end
      metadata_paths.each do |relative|
        metadata = read_json_artifact(relative)
        verify_capture_metadata(relative, metadata)
        @capture_metadata[relative] = metadata
      end
      referenced = []
      @result["captures"].each do |case_id, paths|
        raise Error, "invalid capture list" unless paths.is_a?(Array) && paths.length == paths.uniq.length
        referenced.concat(paths)
      end
      collect_capture_references(@result["observations"], referenced)
      collect_capture_references(@result["process_checks"], referenced)
      collect_capture_references(read_json_artifact("host.json")["boot_identity"], referenced)
      PROBE_CASE_IDS.each do |id|
        next unless @manifest_paths.include?("cases/#{id}/case.json")
        document = read_json_artifact("cases/#{id}/case.json")
        collect_capture_references(document["observations"], referenced)
        collect_capture_references(document["process_checks"], referenced)
      end
      unless referenced.uniq.sort == metadata_paths.sort
        raise Error, "capture metadata reference set mismatch"
      end
      command_records = commands.map do |command|
        Util.canonical(command.slice("case_id", "pid", "kind", "argv", "cwd", "environment_keys"))
      end.sort
      capture_records = @capture_metadata.map do |_path, metadata|
        Util.canonical(metadata.slice("case_id", "pid", "kind", "argv", "cwd", "environment_keys"))
      end.sort
      raise Error, "command/capture metadata mismatch" unless command_records == capture_records
    end

    def collect_capture_references(value, output)
      case value
      when Hash
        value.each do |key, child|
          if key == "capture" && child.is_a?(String)
            output << child
          else
            collect_capture_references(child, output)
          end
        end
      when Array
        value.each { |child| collect_capture_references(child, output) }
      end
    end

    def verify_capture_metadata(relative, metadata)
      Util.fields(metadata, %w[schema case_id label argv cwd environment_keys seconds kind pid status
                               stdout_truncated stderr_truncated stdout stderr], "capture")
      raise Error, "wrong capture schema" unless metadata["schema"] == CAPTURE_SCHEMA
      case_id = Util.string(metadata["case_id"], "capture case")
      label = Util.string(metadata["label"], "capture label")
      raise Error, "unsafe capture label" unless label.match?(/\A[A-Za-z0-9._-]+\z/)
      expected_directory = capture_directory(case_id)
      raise Error, "capture path/case mismatch" unless relative.start_with?(expected_directory + "/")
      unless metadata["argv"].is_a?(Array) && !metadata["argv"].empty? &&
             metadata["argv"].all? { |argument| argument.is_a?(String) }
        raise Error, "invalid capture argv"
      end
      Util.string(metadata["cwd"], "capture cwd")
      raise Error, "capture cwd must be absolute" unless metadata["cwd"].start_with?("/")
      keys = metadata["environment_keys"]
      unless keys.is_a?(Array) && keys.all? { |key| key.is_a?(String) } && keys == keys.uniq.sort
        raise Error, "invalid capture environment keys"
      end
      Util.number(metadata["seconds"], "capture deadline")
      unless %w[observer launcher git helper].include?(metadata["kind"])
        raise Error, "invalid capture kind"
      end
      Util.integer(metadata["pid"], "capture pid", minimum: 1) unless metadata["pid"].nil?
      Util.fields(metadata["status"], %w[exitstatus termsig code timed_out interrupted], "capture status")
      %w[timed_out interrupted].each { |key| Util.boolean(metadata["status"][key], key) }
      %w[stdout stderr].each do |stream|
        Util.boolean(metadata["#{stream}_truncated"], "#{stream} truncated")
        spec = metadata[stream]
        Util.fields(spec, %w[bytes sha256 truncated retained], "capture #{stream}", optional: %w[path redaction_reason])
        Util.integer(spec["bytes"], "capture bytes", maximum: @result["capture_bytes"])
        Util.digest(spec["sha256"], "capture SHA-256")
        Util.boolean(spec["truncated"], "capture stream truncated")
        Util.boolean(spec["retained"], "capture retained")
        raise Error, "capture truncation mismatch" unless spec["truncated"] == metadata["#{stream}_truncated"]
        if spec["retained"]
          path = spec["path"]
          raise Error, "unsafe raw capture path" unless Util.safe_relative?(path) && path.start_with?(expected_directory + "/")
          require_artifact(path)
          bytes = Util.real_file(evidence_path(path), limit: @result["capture_bytes"])
          unless bytes.bytesize == spec["bytes"] && Digest::SHA256.hexdigest(bytes) == spec["sha256"]
            raise Error, "raw capture hash mismatch: #{path}"
          end
          raise Error, "duplicate raw capture path" if @captures_by_path.key?(path)
          @captures_by_path[path] = bytes
        else
          raise Error, "unretained capture has a path" if spec.key?("path")
          Util.string(spec["redaction_reason"], "capture redaction reason")
        end
      end
    end

    def raw_stream(metadata, stream)
      spec = metadata.fetch(stream)
      raise Error, "required raw stream was not retained" unless spec["retained"] == true
      @captures_by_path.fetch(spec["path"])
    end

    def verify_observations
      @result["observations"].each do |case_id, observations|
        raise Error, "invalid observations" unless observations.is_a?(Array)
        observations.each do |observation|
          type = observation["type"]
          case type
          when "ps" then verify_ps_observation(case_id, observation)
          when "pgrep" then verify_pgrep_observation(case_id, observation)
          else raise Error, "unknown observation type"
          end
        end
      end
      @result["process_checks"].each do |case_id, checks|
        checks.each do |check|
          Util.fields(check, %w[phase pid alive identity capture], "process check")
          observation = @observations_by_capture[check["capture"]]
          raise Error, "process check lacks ps observation" unless observation && observation["type"] == "ps"
          unless observation["pid"] == check["pid"] && observation["alive"] == check["alive"] &&
                 observation["record"] == check["identity"]
            raise Error, "process check/observation mismatch"
          end
          raise Error, "recorded final process is alive" if check["phase"] == "final" && check["alive"] != false
        end
      end
      observer_paths = @capture_metadata.select do |_path, metadata|
        argv = metadata["argv"]
        [ @auth["executables"]["ps"]["path"], @auth["executables"]["pgrep"]["path"] ].include?(argv.first)
      end.keys
      raise Error, "raw ps/pgrep capture lacks structured observation" unless observer_paths.sort == @observations_by_capture.keys.sort
      verify_repository_captures
      verify_boot_identity
    end

    def observation_capture(case_id, observation, fields)
      Util.fields(observation, fields, "observation")
      relative = observation["capture"]
      metadata = @capture_metadata[relative]
      raise Error, "observation capture missing" unless metadata && metadata["case_id"] == case_id
      raise Error, "duplicate observation capture reference" if @observations_by_capture.key?(relative)
      @observations_by_capture[relative] = observation
      metadata
    end

    def verify_ps_observation(case_id, observation)
      metadata = observation_capture(case_id, observation, %w[type pid alive record capture])
      pid = Util.integer(observation["pid"], "observed pid", minimum: 1)
      Util.boolean(observation["alive"], "observed alive")
      expected_argv = [@auth["executables"]["ps"]["path"], "-p", pid.to_s, "-o", "pid=,ppid=,pgid=,lstart=,command="]
      raise Error, "ps argv mismatch" unless metadata["argv"] == expected_argv && metadata["kind"] == "observer"
      stdout = raw_stream(metadata, "stdout")
      stderr = raw_stream(metadata, "stderr")
      records = Util.parse_ps(stdout)
      alive = observation["alive"]
      valid = if alive
                records.length == 1 && observation["record"] == records.first && metadata["status"]["code"] == 0
              else
                records.empty? && observation["record"].nil? && metadata["status"]["code"] == 1
              end
      unless valid && stderr.empty? && !metadata["stdout_truncated"] && !metadata["stderr_truncated"]
        raise Error, "ps raw capture/observation mismatch"
      end
    end

    def verify_pgrep_observation(case_id, observation)
      metadata = observation_capture(case_id, observation, %w[type ppid children capture])
      ppid = Util.integer(observation["ppid"], "observed ppid", minimum: 1)
      expected_argv = [@auth["executables"]["pgrep"]["path"], "-P", ppid.to_s]
      raise Error, "pgrep argv mismatch" unless metadata["argv"] == expected_argv && metadata["kind"] == "observer"
      stdout = raw_stream(metadata, "stdout")
      stderr = raw_stream(metadata, "stderr")
      text = stdout.dup.force_encoding(Encoding::UTF_8)
      raise Error, "invalid pgrep UTF-8" unless text.valid_encoding?
      children = text.lines.reject { |line| line.strip.empty? }.map do |line|
        raise Error, "malformed pgrep output" unless line.strip.match?(/\A\d+\z/)
        line.strip.to_i
      end.uniq
      code = children.empty? ? 1 : 0
      unless observation["children"] == children && metadata["status"]["code"] == code &&
             stderr.empty? && !metadata["stdout_truncated"] && !metadata["stderr_truncated"]
        raise Error, "pgrep raw capture/observation mismatch"
      end
    end

    def verify_boot_identity
      host = read_json_artifact("host.json")
      boot = host["boot_identity"]
      Util.fields(boot, %w[stdout sha256 capture], "boot identity")
      metadata = @capture_metadata[boot["capture"]]
      expected_argv = [@auth["executables"]["sysctl"]["path"], "-n", "kern.boottime"]
      unless metadata && metadata["case_id"] == "global" && metadata["argv"] == expected_argv &&
             metadata["kind"] == "observer" && metadata["status"]["code"] == 0
        raise Error, "boot identity capture mismatch"
      end
      stdout = raw_stream(metadata, "stdout")
      stderr = raw_stream(metadata, "stderr")
      unless !stdout.empty? && stdout == boot["stdout"] && Digest::SHA256.hexdigest(stdout) == boot["sha256"] &&
             stderr.empty? && !metadata["stdout_truncated"] && !metadata["stderr_truncated"]
        raise Error, "boot identity raw bytes mismatch"
      end
    end

    def verify_repository_captures
      metadata = @capture_metadata.values.select { |item| item["case_id"] == "repository" }
      %w[rev-parse remote].each do |operation|
        selected = metadata.select { |item| item["argv"].drop(1).first == operation }
        raise Error, "missing repository #{operation} captures" if selected.length < 2
        selected.each do |item|
          stdout = raw_stream(item, "stdout").dup.force_encoding(Encoding::UTF_8)
          expected = operation == "rev-parse" ? @auth["repository"]["head"] : @auth["repository"]["remote_url"]
          raise Error, "repository #{operation} raw value mismatch" unless stdout.valid_encoding? && stdout.strip == expected
        end
      end
      statuses = metadata.select { |item| item["argv"].include?("status") }
      raise Error, "missing repository status captures" if statuses.length < 2
      statuses.each do |item|
        spec = item["stdout"]
        unless spec["retained"] == false && spec["bytes"] == 0 && spec["sha256"] == EMPTY_SHA256 &&
               item["status"]["code"] == 0
          raise Error, "repository status was not empty"
        end
      end
    end

    def verify_snapshots
      entries = @result["snapshots"].dup
      @result["case_snapshots"].each_value { |value| entries.concat(value) }
      entries.each do |entry|
        Util.fields(entry, %w[name root path sha256 live], "snapshot entry")
        Util.string(entry["name"], "snapshot name")
        Util.string(entry["root"], "snapshot root")
        raise Error, "snapshot root must be absolute" unless entry["root"].start_with?("/")
        Util.boolean(entry["live"], "snapshot live")
        relative = entry["path"]
        require_artifact(relative)
        bytes = Util.real_file(evidence_path(relative))
        raise Error, "snapshot entry hash mismatch" unless Digest::SHA256.hexdigest(bytes) == entry["sha256"]
        document = JSON.parse(bytes.dup.force_encoding(Encoding::UTF_8))
        Util.fields(document, %w[root root_mode directories files symlinks nonregular], "snapshot")
        raise Error, "snapshot root mismatch" unless document["root"] == entry["root"]
        validate_snapshot_document(document)
        raise Error, "duplicate snapshot reference" if @snapshots.key?(relative)
        @snapshots[relative] = [entry, document]
      end
      global_names = @result["snapshots"].map { |entry| entry["name"] }
      unless global_names.count("outside-before") == 1 && global_names.count("outside-after") == 1
        raise Error, "global outside snapshots are incomplete"
      end
      after = @result["snapshots"].find { |entry| entry["name"] == "outside-after" }
      raise Error, "outside-after is not live" unless after["live"] == true
    rescue JSON::ParserError => error
      raise Error, "invalid snapshot JSON: #{error.message}"
    end

    def validate_snapshot_document(document)
      Util.integer(document["root_mode"], "snapshot root mode", maximum: 0o777)
      unless document["directories"].is_a?(Hash) && document["files"].is_a?(Hash) &&
             document["symlinks"].is_a?(Hash) && document["nonregular"].is_a?(Array)
        raise Error, "invalid snapshot collection types"
      end
      document["directories"].each do |path, mode|
        raise Error, "unsafe snapshot directory" unless Util.safe_relative?(path)
        Util.integer(mode, "snapshot directory mode", maximum: 0o777)
      end
      document["files"].each do |path, spec|
        raise Error, "unsafe snapshot file" unless Util.safe_relative?(path)
        Util.fields(spec, %w[bytes sha256 mode], "snapshot file")
        Util.integer(spec["bytes"], "snapshot file bytes")
        Util.digest(spec["sha256"], "snapshot file SHA-256")
        Util.integer(spec["mode"], "snapshot file mode", maximum: 0o777)
      end
      document["symlinks"].each do |path, spec|
        raise Error, "unsafe snapshot symlink" unless Util.safe_relative?(path)
        Util.fields(spec, %w[target mode], "snapshot symlink")
        Util.string(spec["target"], "snapshot symlink target")
        Util.integer(spec["mode"], "snapshot symlink mode", maximum: 0o777)
      end
      unless document["nonregular"].all? { |path| Util.safe_relative?(path) } &&
             document["nonregular"].length == document["nonregular"].uniq.length
        raise Error, "invalid snapshot nonregular entries"
      end
    end

    def verify_external_and_live
      unless Socket.gethostname == @auth["approval"]["environment"] && RbConfig::CONFIG["host_os"].match?(/darwin/i)
        raise PendingLive, "live verification host differs from the approved probe host"
      end
      verify_external_identities
      @snapshots.each do |_relative, (entry, document)|
        next unless entry["live"]
        begin
          current = Util.snapshot(entry["root"])
        rescue Error => error
          raise PendingLive, "live snapshot unavailable for #{entry["name"]}: #{error.message}"
        end
        @live_checks += 1
        raise Error, "live snapshot mismatch: #{entry["name"]}" unless current == document
      end
      verify_live_repository
    end

    def verify_external_identities
      @auth["executables"].each do |name, spec|
        bytes = begin
          Util.real_file(spec["path"])
        rescue Error => error
          raise PendingLive, "external executable unavailable: #{name}: #{error.message}"
        end
        stat = File.lstat(spec["path"])
        unless File.executable?(spec["path"]) && Digest::SHA256.hexdigest(bytes) == spec["sha256"] && !stat.symlink?
          raise Error, "external executable mismatch: #{name}"
        end
        @live_checks += 1
      end
      @auth["harness"].each do |key, _expected|
        next unless key.end_with?("_path")
        digest_key = key.sub(/_path\z/, "_sha256")
        bytes = begin
          Util.real_file(@auth["harness"][key])
        rescue Error => error
          raise PendingLive, "external harness file unavailable: #{key}: #{error.message}"
        end
        actual = Digest::SHA256.hexdigest(bytes)
        raise Error, "external harness mismatch: #{key}" unless actual == @auth["harness"][digest_key]
        @live_checks += 1
      end
    end

    def verify_live_repository
      repository = @auth["repository"]
      begin
        root = File.realpath(repository["path"])
        raise Error, "live repository realpath mismatch" unless root == repository["path"]
        index = File.join(root, ".git", "index")
        index_stat = File.lstat(index)
        index_bytes = Util.real_file(index)
        unless index_stat.file? && !index_stat.symlink? &&
               Digest::SHA256.hexdigest(index_bytes) == repository["index_sha256"] &&
               (index_stat.mode & 0o777) == repository["index_mode"]
          raise Error, "live repository index mismatch"
        end
        repository["files"].each do |relative, spec|
          path = File.join(root, relative)
          stat = File.lstat(path)
          bytes = Util.real_file(path)
          unless stat.file? && !stat.symlink? && Digest::SHA256.hexdigest(bytes) == spec["sha256"] &&
                 (stat.mode & 0o777) == spec["mode"]
            raise Error, "live repository file mismatch: #{relative}"
          end
        end
        @live_checks += 1
      rescue SystemCallError => error
        raise PendingLive, "live repository unavailable: #{error.message}"
      end
    end

    def write_report
      status = if !@errors.empty?
                 "FAIL"
               elsif !@pending.empty?
                 "PENDING_LIVE_VERIFICATION"
               else
                 "PASS"
               end
      values = if @result && @result["cases"].is_a?(Hash)
                 PROBE_CASE_IDS.map do |id|
                   @result["cases"][id].is_a?(Hash) ? @result["cases"][id]["status"] : nil
                 end
               else
                 []
               end
      cases_accepted = values.length == PROBE_CASE_IDS.length && values.all? { |value| value == "PASS" }
      orderly_a9_failure = @result && @result["status"] == "FAIL" && @result["fatal_kind"].nil? &&
        !@result["qualification_blocker"].nil? && cases_accepted
      evidence_accepted = status == "PASS" && cases_accepted &&
        (@result["status"] == "PENDING_VERIFICATION" || orderly_a9_failure)
      qualification_accepted = evidence_accepted && @result["status"] == "PENDING_VERIFICATION" &&
        @result["qualification_blocker"].nil?
      a10_status = status == "PASS" ? "PASS" : status == "FAIL" ? "FAIL" : "BLOCKED"
      report = {
        "schema" => SCHEMA, "phase" => "H07A", "run_id" => @auth["run_id"],
        "status" => status, "evidence_integrity" => @internal_pass ? "PASS" : "FAIL",
        "evidence_accepted" => evidence_accepted, "qualification_accepted" => qualification_accepted,
        "accepted" => qualification_accepted, "a10" => { "status" => a10_status },
        "target_status" => @result && @result["status"],
        "target_qualification_blocker" => @result && @result["qualification_blocker"],
        "authorization_sha256" => @authority.sha256, "result_sha256" => @result_sha256,
        "verifier_sha256" => @auth["harness"]["verifier_sha256"],
        "verifier_argv" => @authority.verifier_argv,
        "live_checks_passed" => @live_checks, "live_pending" => @pending,
        "live_git_head_status_recomputed" => false,
        "recorded_final_process_absence_verified" => @internal_pass,
        "present_day_process_absence_claimed" => false,
        "independent_network_monitoring_claimed" => false,
        "child_processes_started" => 0, "network_requests_made" => 0,
        "errors" => @errors, "evidence_root" => @evidence
      }
      @report_value = report
      bytes = JSON.pretty_generate(report) + "\n"
      raise Error, "report already exists" if File.exist?(@report) || File.symlink?(@report)
      File.open(@report, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(bytes) }
      File.chmod(0o600, @report)
    end
  end

  # Strict verifier CLI. --execute permits local evidence reads and one report write only.
  module CLI
    module_function

    def run(arguments, out: $stdout, err: $stderr)
      original = arguments.dup
      options = {}
      until arguments.empty?
        flag = arguments.shift
        case flag
        when "--authorization", "--authorization-sha256", "--root", "--report"
          key = flag.delete_prefix("--").tr("-", "_")
          raise Error, "duplicate #{flag}" if options.key?(key)
          raise Error, "missing value for #{flag}" if arguments.empty?
          options[key] = arguments.shift
        when "--execute"
          raise Error, "duplicate --execute" if options[:execute]
          options[:execute] = true
        else
          raise Error, "unknown argument: #{flag}"
        end
      end
      unless options.keys.map(&:to_s).sort == %w[authorization authorization_sha256 execute report root] && options[:execute] == true
        raise Error, "usage: h07a_verify.rb --authorization PATH --authorization-sha256 SHA256 --root PATH --report PATH --execute"
      end
      Util.string(options["root"], "root")
      Util.string(options["report"], "report")
      root = File.expand_path(options["root"])
      report = File.expand_path(options["report"])
      raise Error, "root and report must be absolute" unless root.start_with?("/") && report.start_with?("/")
      raise Error, "root realpath mismatch" unless File.realpath(root) == root && File.lstat(root).directory? &&
        !File.lstat(root).symlink? && (File.lstat(root).mode & 0o777) == 0o700
      evidence = File.join(root, "evidence")
      raise Error, "evidence realpath mismatch" unless File.realpath(evidence) == evidence &&
        File.lstat(evidence).directory? && !File.lstat(evidence).symlink? && (File.lstat(evidence).mode & 0o777) == 0o700
      parent = File.dirname(report)
      raise Error, "report parent realpath mismatch" unless File.realpath(parent) == parent &&
        (File.lstat(parent).mode & 0o777) == 0o700
      raise Error, "report must be outside evidence root" if report.start_with?(evidence + "/")
      raise Error, "report already exists" if File.exist?(report) || File.symlink?(report)
      actual = [File.realpath(RbConfig.ruby), File.realpath($PROGRAM_NAME), *original]
      authority = Authority.new(path: options["authorization"],
                                expected_sha256: options["authorization_sha256"],
                                actual_argv: actual, root: root, output: report)
      verifier_path = File.realpath($PROGRAM_NAME)
      verification = Verification.new(authority: authority, root: root, evidence: evidence,
                                      report: report, verifier_path: verifier_path)
      code = verification.run
      summary = verification.report_value ? verification.report_value.slice(
        "status", "evidence_integrity", "evidence_accepted", "qualification_accepted", "accepted", "target_status"
      ) : { "status" => "BLOCKED" }
      out.puts JSON.pretty_generate(summary.merge("report" => report))
      code
    rescue StandardError => error
      err.puts "ERROR: #{error.class}: #{error.message}"
      2
    end
  end
end

exit H07AVerify::CLI.run(ARGV) if $PROGRAM_NAME == __FILE__
