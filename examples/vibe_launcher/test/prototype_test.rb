#!/usr/bin/env ruby
# frozen_string_literal: true

require "minitest/autorun"
require "digest"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"
require_relative "../prototype"

# Fake-executable contract tests for the external H03 launcher. No test calls Mistral.
class VibeLauncherPrototypeTest < Minitest::Test
  # Builds an isolated source repository and generated fake Git/Vibe executables.
  def setup
    @root = File.realpath(Dir.mktmpdir("vibe-h03-test-"))
    @repository = File.join(@root, "repository")
    @fake_bin = File.join(@root, "fake-bin")
    FileUtils.mkdir_p([@repository, @fake_bin])
    File.write(File.join(@repository, "README.md"), "fake source\n")
    FileUtils.mkdir_p(File.join(@repository, "lib"))
    File.write(File.join(@repository, "lib", "source.rb"), "# fake source\n")
    FileUtils.mkdir_p(File.join(@repository, ".git"))
    File.write(File.join(@repository, ".git", "index"), "fake index bytes\n")
    @head = "a" * 40
    @remote = "git@example.test:dtnorris/agent-coding-tool.git"
    @credential = "H03_DUMMY_NOT_A_CREDENTIAL_7f3ab91c"
    @fake_git = write_executable("git", fake_git_script)
    @fake_vibe = write_executable("vibe", fake_vibe_script)
    @sequence = 0
  end

  # Removes only the test's own temporary directory after every example.
  def teardown
    FileUtils.remove_entry(@root) if @root && File.directory?(@root)
  end

  # Default mode performs Git/Vibe preflight but never starts headless inference.
  def test_preflight_has_no_inference_and_preserves_source
    before = source_digest
    run = run_launcher("success", execute: false)
    assert_equal 0, run[:code], run[:err]
    assert_equal "preflight_ok", run[:result]["status"]
    assert_equal 0, run[:result]["inference_attempts"]
    refute File.exist?(run_count_path)
    assert_equal before, source_digest
    assert_equal "fake source\n", File.read(File.join(run[:evidence], "workspace", "README.md"))
    assert_equal 0o600, File.stat(File.join(run[:evidence], "workspace", "README.md")).mode & 0o777
    refute_empty run[:result]["argv"]
    assert_empty run[:result]["argv"] & VibeLauncher::FORBIDDEN_ARGV
  end

  # Exact approved argv, isolated environment, one successful attempt and redaction.
  def test_execute_success_has_exact_argv_environment_and_redaction
    before = source_digest
    run = run_launcher("success", execute: true)
    assert_equal 0, run[:code], run[:err]
    assert_equal "success", run[:result]["status"]
    assert_equal 1, run[:result]["inference_attempts"]
    assert_equal 1, File.read(run_count_path).to_i
    invocation = read_jsonl(vibe_log_path).last
    assert_equal run[:expected_argv], invocation["argv"]
    # macOS can inject __CF_USER_TEXT_ENCODING after Process.spawn.
    allowed_env_extras = RUBY_PLATFORM.include?("darwin") ? ["__CF_USER_TEXT_ENCODING"] : []
    assert_equal run[:result]["environment_keys"], invocation["env_keys"].sort - allowed_env_extras
    assert_includes invocation["env_keys"], "H03_TEST_API_KEY"
    refute_includes invocation["env_keys"], "UNRELATED_SECRET"
    assert_equal @credential, invocation["credential"]
    assert_equal before, source_digest
    assert_equal "done", File.read(File.join(run[:evidence], "final-response.txt")).strip
    assert_file_tree_excludes_credential(run[:evidence])
    assert_includes File.read(File.join(run[:evidence], "run.stderr")), "[REDACTED_H03_CREDENTIAL]"
    assert_equal ["run.stderr"], run[:result]["redactions"]
    verify_artifact_hashes(run[:result], run[:evidence])
  end

  # Any argv difference refuses execution before the headless child starts.
  def test_approval_argv_mismatch_fails_closed
    run = run_launcher("success", execute: true) do |authorization|
      authorization["approval"]["approved_argv"][-1] = "different"
    end
    assert_equal 2, run[:code]
    assert_equal "failed", run[:result]["status"]
    assert_equal 0, run[:result]["inference_attempts"]
    refute File.exist?(run_count_path)
    assert_includes run[:result]["errors"].join("\n"), "approved argv differs"
  end

  # Missing operator credential also refuses execution before inference.
  def test_missing_credential_fails_before_inference
    run = run_launcher("success", execute: true, credential: nil)
    assert_equal 2, run[:code]
    assert_equal 0, run[:result]["inference_attempts"]
    refute File.exist?(run_count_path)
    assert_includes run[:result]["errors"].join("\n"), "credential is missing"
  end

  # Auth failure is returned as evidence with exactly one attempt and no retry.
  def test_auth_failure_has_exactly_one_attempt
    run = run_launcher("auth", execute: true)
    assert_equal 1, run[:code]
    assert_equal "failed", run[:result]["status"]
    assert_equal 1, run[:result]["inference_attempts"]
    assert_equal 1, File.read(run_count_path).to_i
    assert_equal "config_error", run[:result]["export"]["outcome"]
    assert_file_tree_excludes_credential(run[:evidence])
  end

  # The independent short wall clock kills only the fake child process group.
  def test_timeout_is_bounded_and_recorded
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    run = run_launcher("timeout", execute: true, limits: { "time_limit_seconds" => 0.1, "wall_clock_seconds" => 0.4 })
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal 124, run[:code]
    assert_operator elapsed, :<, 5.0
    assert_equal true, run[:result]["process"]["timed_out"]
    assert_equal 1, File.read(run_count_path).to_i
  end

  # A fake child signals its direct parent to exercise interrupt cleanup safely.
  def test_interrupt_is_recorded_and_cleans_child_group
    run = run_launcher("interrupt", execute: true)
    assert_equal 130, run[:code]
    assert_equal "interrupted", run[:result]["status"]
    assert_equal true, run[:result]["process"]["interrupted"]
    assert_equal 1, File.read(run_count_path).to_i
  end

  # Missing, unknown-version and unknown-field exports are all strict failures.
  def test_missing_and_malformed_exports_fail_closed
    {
      "missing" => "missing or unsafe export.json",
      "schema" => "invalid schema_version",
      "unknown_field" => "missing or unknown fields",
      "utf8" => "not valid UTF-8"
    }.each do |mode, message|
      run = run_launcher(mode, execute: true)
      assert_equal 2, run[:code], mode
      assert_equal "failed", run[:result]["status"], mode
      assert_includes run[:result]["errors"].join("\n"), message, mode
      assert_equal 1, run[:result]["inference_attempts"], mode
      File.delete(run_count_path) if File.exist?(run_count_path)
    end
  end

  # Config drift, warnings, subagents, bad final output and malformed types fail.
  def test_semantic_evidence_failures_are_not_accepted
    %w[drift warning subagent bad_final bad_types index_drift final_utf8].each do |mode|
      run = run_launcher(mode, execute: true)
      assert_equal 2, run[:code], mode
      assert_equal "failed", run[:result]["status"], mode
      assert_equal 1, run[:result]["inference_attempts"], mode
      File.delete(run_count_path) if File.exist?(run_count_path)
    end
  end

  # Oversized streams are bounded and treated as failed evidence, not success.
  def test_capture_truncation_fails_closed
    run = run_launcher("large", execute: true)
    assert_equal 2, run[:code]
    assert_equal true, run[:result]["process"]["stderr_truncated"]
    assert_operator File.size(File.join(run[:evidence], "run.stderr")), :<=, VibeLauncher::CAPTURE_LIMIT
    assert_includes run[:result]["errors"].join("\n"), "capture truncated"
  end

  # Dirty source state refuses the run before Vibe version/help or inference.
  def test_dirty_source_is_refused
    File.write(File.join(@fake_bin, "dirty"), " M README.md\0")
    run = run_launcher("success", execute: true)
    assert_equal 2, run[:code]
    assert_includes run[:result]["errors"].join("\n"), "not clean"
    refute File.exist?(run_count_path)
    assert_empty read_jsonl(vibe_log_path)
  end

  # A tracked symlink is refused rather than copied or followed.
  def test_tracked_symlink_is_refused
    File.symlink("README.md", File.join(@repository, "link.md"))
    run = run_launcher("success", execute: true)
    assert_equal 2, run[:code]
    assert_includes run[:result]["errors"].join("\n"), "not a regular file"
    refute File.exist?(run_count_path)
  end

  # Project instruction context is refused because system-prompt replacement is not a boundary.
  def test_project_agents_file_is_refused
    File.write(File.join(@repository, "AGENTS.md"), "untrusted project context\n")
    run = run_launcher("success", execute: true)
    assert_equal 2, run[:code]
    assert_includes run[:result]["errors"].join("\n"), "unsafe repository path"
    refute File.exist?(run_count_path)
  end

  # Unknown authorization fields fail before creating an evidence directory.
  def test_unknown_authorization_field_is_refused
    run = run_launcher("success", execute: true) { |authorization| authorization["unknown"] = true }
    assert_equal 2, run[:code]
    assert_nil run[:result]
    refute File.exist?(run_count_path)
    assert_includes run[:err], "missing or unknown fields"
  end

  private

  # Writes one generated executable with a direct Ruby shebang and mode 0700.
  def write_executable(name, content)
    path = File.join(@fake_bin, name)
    File.write(path, content)
    File.chmod(0o700, path)
    path
  end

  # Returns a fake Git that reports the pinned identity and actual regular files.
  def fake_git_script
    <<~RUBY
      #!/usr/bin/env ruby
      require "json"
      root = File.dirname(__FILE__)
      File.open(File.join(root, "git-invocations.jsonl"), "a") do |file|
        file.puts(JSON.generate("argv" => ARGV, "env_keys" => ENV.keys.sort, "cwd" => Dir.pwd))
      end
      arguments = ARGV.dup
      arguments.shift if arguments.first == "--no-optional-locks"
      case arguments.first
      when "rev-parse"
        puts "#{@head}"
      when "remote"
        puts "#{@remote}"
      when "status"
        dirty = File.join(root, "dirty")
        print File.read(dirty) if File.exist?(dirty)
      when "ls-files"
        Dir.glob(File.join(Dir.pwd, "**", "*"), File::FNM_DOTMATCH).sort.each do |path|
          next unless File.file?(path)
          relative = path.delete_prefix(Dir.pwd + "/")
          next if relative == ".git" || relative.start_with?(".git/")
          STDOUT.write("H 100644 #{"a" * 40} 0\\t\#{relative}\\0")
        end
      else
        warn "unexpected fake git argv"
        exit 2
      end
    RUBY
  end

  # Returns a fake Vibe supporting preflight and deterministic headless outcomes.
  def fake_vibe_script
    <<~'RUBY'
      #!/usr/bin/env ruby
      require "json"
      require "fileutils"
      require "time"
      ROOT = File.dirname(__FILE__)
      ALLOWED = %w[read_file write_file edit].freeze
      DISABLED = %w[bash git_bash powershell web_search fetch task subagent background_process skill].freeze
      FALSE_KEYS = %w[
        enable_mcp enable_connectors enable_auto_approve enable_subagents
        enable_background_processes enable_update_checks enable_notifications enable_telemetry
        enable_otel enable_model_catalog enable_builtin_models enable_pr_monitoring
        experimental_enable_remote_plugins experimental_enable_registry_skills
        experimental_enable_document_library_connector experimental_enable_mistral_mcp_connector
        experimental_enable_sandbox experimental_shared_app_server experimental_target_runtime
      ].freeze

      # Records argv and environment metadata without logging unrelated values.
      def record
        File.open(File.join(ROOT, "vibe-invocations.jsonl"), "a") do |file|
          file.puts(JSON.generate(
            "argv" => [File.realpath($PROGRAM_NAME), *ARGV], "env_keys" => ENV.keys.sort, "cwd" => Dir.pwd,
            "credential" => ENV["H03_TEST_API_KEY"]
          ))
        end
      end

      # Returns one option value from the direct argv.
      def option(flag)
        index = ARGV.index(flag)
        index ? ARGV[index + 1] : nil
      end

      # Builds the expected pinned generic-provider effective config.
      def config
        value = {
          "strict_config" => true, "active_model" => "h03-pinned",
          "allowed_models" => ["mistral-large-4-0"], "default_approval_policy" => "accept-edits",
          "bypass_tool_permissions" => false, "enabled_tools" => ALLOWED,
          "disabled_tools" => DISABLED, "outside_workdir" => "deny",
          "api_retry_max_elapsed_time" => 0.0, "output_limit_retries" => 0,
          "compaction_reasoning_limit_tokens" => 0, "agent_max_output_tokens" => 1024,
          "compaction_max_output_tokens" => 1024,
          "experiments" => { "enable" => false },
          "session_logging" => { "enabled" => true, "generate_titles" => false },
          "providers" => [{
            "name" => "mistral", "api_base" => "https://api.mistral.ai/v1",
            "api_key_env_var" => "H03_TEST_API_KEY", "backend" => "generic",
            "credential_command" => [], "extra_headers" => {}, "env_http_headers" => {}
          }],
          "models" => [{
            "alias" => "h03-pinned", "name" => "mistral-large-4-0", "provider" => "mistral",
            "max_context_length" => 8192, "max_output_tokens" => 1024,
            "input_price" => 2.0, "output_price" => 6.0, "cached_input_price" => 0.5,
            "supports_images" => false, "thinking" => "off"
          }],
          "tools" => {}
        }
        FALSE_KEYS.each { |key| value[key] = false }
        ALLOWED.each { |tool| value["tools"][tool] = { "permission" => "always", "outside_workdir" => "deny" } }
        %w[bash git_bash powershell].each { |tool| value["tools"][tool] = { "permission" => "never" } }
        value
      end

      # Builds one structurally complete export for the fake default limits.
      def export(outcome, exit_code)
        now = Time.now.utc.iso8601
        {
          "outcome" => outcome, "stop_reason" => nil,
          "error" => outcome == "finished" ? nil : { "message" => "fake auth failure", "code" => "invalid_api_key" },
          "session_id" => outcome == "finished" ? "fake-session" : nil,
          "usage" => outcome == "finished" ? {
            "input_tokens" => 10, "output_tokens" => 5, "cached_input_tokens" => 0, "total_tokens" => 15
          } : nil,
          "cost_usd" => outcome == "finished" ? 0.001 : nil,
          "steps" => outcome == "finished" ? 1 : 0,
          "config" => config, "schema_version" => 1, "vibe_version" => "3.2.7",
          "journal_dir" => outcome == "finished" ? "session" : nil,
          "started_at" => now, "ended_at" => now,
          "limits" => { "max_turns" => 2, "max_price" => 0.05, "max_tokens" => 1000, "time_limit_s" => 1.0 },
          "exit_code" => exit_code
        }
      end

      # Writes one fake export and its minimal session journal.
      def write_export(value, directory)
        FileUtils.mkdir_p(directory)
        File.write(File.join(directory, "export.json"), JSON.pretty_generate(value))
        if value["journal_dir"]
          journal = File.join(directory, value["journal_dir"])
          FileUtils.mkdir_p(journal)
          File.write(File.join(journal, "meta.json"), JSON.generate("session_id" => value["session_id"]))
        end
      end

      # Writes a minimal valid completed assistant history array.
      def write_final(text)
        now = Time.now.utc.iso8601
        puts JSON.generate([
          { "type" => "message", "role" => "user", "content" => [] },
          {
            "id" => "assistant-1", "sessionId" => "fake-session", "turnId" => "turn-1",
            "createdAt" => now, "updatedAt" => now, "generationStatus" => "completed",
            "type" => "message", "role" => "assistant",
            "content" => [{ "type" => "text", "text" => text }]
          }
        ])
      end

      record
      if ARGV == ["--version"]
        puts "vibe 3.2.7"
        exit 0
      end
      if ARGV == ["--help"]
        puts %w[--workdir --prompt-file --system-prompt-file --output-dir --output --model --thinking
                --approval-policy --max-turns --max-tokens --max-price --time-limit
                --enabled-tools --disabled-tools]
        exit 0
      end

      count_path = File.join(ROOT, "run-count")
      File.write(count_path, (File.exist?(count_path) ? File.read(count_path).to_i + 1 : 1).to_s)
      mode = File.read(option("--prompt-file")).strip
      directory = option("--output-dir")
      case mode
      when "timeout"
        sleep 30
      when "interrupt"
        Process.kill("INT", Process.ppid)
        sleep 30
      when "missing"
        puts "[]"
        exit 0
      when "utf8"
        FileUtils.mkdir_p(directory)
        File.binwrite(File.join(directory, "export.json"), "\xFF".b)
        exit 0
      when "large"
        STDERR.write("x" * (1_048_576 + 20_000))
        write_export(export("config_error", 1), directory)
        exit 1
      else
        value = export(mode == "auth" ? "config_error" : "finished", mode == "auth" ? 1 : 0)
        value["schema_version"] = 2 if mode == "schema"
        value["unexpected"] = true if mode == "unknown_field"
        value["config"]["enable_mcp"] = true if mode == "drift"
        value["config"]["providers"] = "bad" if mode == "bad_types"
        value["warnings"] = [{ "message" => "fake warning", "source" => nil }] if mode == "warning"
        value["subagents"] = [{ "id" => "forbidden" }] if mode == "subagent"
        if mode == "index_drift"
          File.open(File.expand_path("../repository/.git/index", ROOT), "a") { |file| file.write("drift") }
        end
        write_export(value, directory)
        warn "fake stderr #{ENV['H03_TEST_API_KEY']}"
        if mode == "auth"
          puts "[]"
          exit 1
        end
        File.write(File.join(option("--workdir"), "vibe-output.txt"), "disposable\n") if mode == "success"
        if mode == "final_utf8"
          STDOUT.write("\xFF".b)
        elsif mode == "bad_final"
          puts "[]"
        else
          write_final("done")
        end
        exit 0
      end
    RUBY
  end

  # Runs one launcher with strict generated authority and optional fake limits.
  def run_launcher(mode, execute:, limits: {}, credential: @credential)
    @sequence += 1
    evidence = File.join(@root, "evidence-#{@sequence}-#{mode}")
    authorization = authorization(evidence, mode, execute, limits)
    authorization["approval"]["approved_argv"] = expected_argv(evidence, authorization).map do |argument|
      argument.gsub(evidence, "${evidence_dir}")
    end if execute
    yield authorization if block_given?
    authorization_path = File.join(@root, "authorization-#{@sequence}.json")
    File.write(authorization_path, JSON.pretty_generate(authorization))
    out = StringIO.new
    err = StringIO.new
    env = { "PATH" => "/usr/bin:/bin", "UNRELATED_SECRET" => "must-not-leak" }
    env["H03_TEST_API_KEY"] = credential if credential
    launcher = VibeLauncher::Launcher.new(authorization_path: authorization_path, evidence_dir: evidence,
                                          execute: execute, env: env, out: out, err: err)
    code = launcher.run
    result_path = File.join(evidence, "result.json")
    {
      code: code, result: File.file?(result_path) ? JSON.parse(File.read(result_path)) : nil,
      evidence: evidence, out: out.string, err: err.string,
      expected_argv: expected_argv(evidence, authorization)
    }
  end

  # Builds the complete strict authorization document for one fake run.
  def authorization(evidence, mode, execute, limit_overrides)
    limits = {
      "max_turns" => 2, "max_tokens" => 1000, "max_price_usd" => 0.05,
      "time_limit_seconds" => 1.0, "wall_clock_seconds" => 3.0
    }.merge(limit_overrides)
    {
      "schema" => "vibe-launcher-authorization/v1",
      "repository" => { "path" => File.realpath(@repository), "head" => @head, "remote_url" => @remote },
      "executables" => {
        "git" => { "path" => File.realpath(@fake_git), "sha256" => Digest::SHA256.file(@fake_git).hexdigest },
        "vibe" => { "path" => File.realpath(@fake_vibe), "sha256" => Digest::SHA256.file(@fake_vibe).hexdigest,
                    "version" => "3.2.7" }
      },
      "credential_env" => "H03_TEST_API_KEY",
      "model" => {
        "alias" => "h03-pinned", "name" => "mistral-large-4-0", "provider" => "mistral",
        "api_base" => "https://api.mistral.ai/v1", "max_context_length" => 8192,
        "max_output_tokens" => 1024, "input_price_per_million" => 2.0,
        "output_price_per_million" => 6.0, "cached_input_price_per_million" => 0.5
      },
      "prompt" => mode,
      "limits" => limits,
      "approval" => {
        "environment" => execute ? "Ruby Minitest with generated fake executables; no inference" : "",
        "approved_argv" => [],
        "evidence" => execute ? ["fake-test-only-not-real-execution-evidence"] : [],
        "independent_limits_verified" => execute,
        "physical_no_shell_probes_passed" => execute,
        "real_execution_approved" => execute
      }
    }
  end

  # Independently constructs the exact argv expected from the authorization.
  def expected_argv(evidence, authorization)
    limits = authorization["limits"]
    model = authorization["model"]
    [
      File.realpath(@fake_vibe),
      "--workdir", File.join(evidence, "workspace"),
      "--prompt-file", File.join(evidence, "prompt.txt"),
      "--system-prompt-file", File.join(evidence, "system-prompt.txt"),
      "--output-dir", File.join(evidence, "export"),
      "--output", "json", "--model", model["alias"], "--thinking", "off",
      "--approval-policy", "accept-edits", "--max-turns", limits["max_turns"].to_s,
      "--max-tokens", limits["max_tokens"].to_s, "--max-price", limits["max_price_usd"].to_s,
      "--time-limit", limits["time_limit_seconds"].to_s,
      *VibeLauncher::ALLOWED_TOOLS.flat_map { |tool| ["--enabled-tools", tool] },
      *VibeLauncher::DISABLED_TOOLS.flat_map { |tool| ["--disabled-tools", tool] }
    ]
  end

  # Returns the fake headless attempt counter path.
  def run_count_path
    File.join(@fake_bin, "run-count")
  end

  # Returns the fake Vibe invocation log path.
  def vibe_log_path
    File.join(@fake_bin, "vibe-invocations.jsonl")
  end

  # Parses a JSONL file, treating an absent log as empty.
  def read_jsonl(path)
    return [] unless File.exist?(path)
    File.readlines(path).map { |line| JSON.parse(line) }
  end

  # Hashes every source file to detect any source modification.
  def source_digest
    Dir.glob(File.join(@repository, "**", "*")).select { |path| File.file?(path) }.sort.to_h do |path|
      [path.delete_prefix(@repository + "/"), Digest::SHA256.file(path).hexdigest]
    end
  end

  # Scans every retained regular file for the dummy credential bytes.
  def assert_file_tree_excludes_credential(root)
    Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH).select { |path| File.file?(path) }.each do |path|
      refute_includes File.binread(path), @credential, path
    end
  end

  # Recomputes every result artifact hash and byte count.
  def verify_artifact_hashes(result, evidence)
    result["artifacts"].each do |artifact|
      path = File.join(evidence, artifact["path"])
      assert_equal File.size(path), artifact["bytes"], artifact["path"]
      assert_equal Digest::SHA256.file(path).hexdigest, artifact["sha256"], artifact["path"]
    end
  end
end
