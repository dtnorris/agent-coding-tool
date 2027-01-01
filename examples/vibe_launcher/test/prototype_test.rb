#!/usr/bin/env ruby
# frozen_string_literal: true

require "minitest/autorun"
require "digest"
require "fileutils"
require "json"
require "stringio"
require "time"
require "tmpdir"
require_relative "../prototype"
require_relative "fixtures/tool_evidence"

# Launcher contract tests with no child processes and no Mistral requests.
class VibeLauncherPrototypeTest < Minitest::Test
  # Minimal wait-status values for CommandRunner::Result without spawning.
  FakeStatus = Struct.new(:exitstatus, :termsig)

  # Strict in-process replacement for Git and Vibe at the CommandRunner boundary.
  class FakeRunner
    attr_reader :calls, :headless_calls
    attr_accessor :git_status
    attr_reader :tracked

    # Binds source identity, fake outcomes, tracked entries, and authorized limits.
    def initialize(repository:, head:, remote:, mode:, credential:, tracked:, limits:,
                   vibe_path:, headless_argv:)
      @repository = repository
      @head = head
      @remote = remote
      @mode = mode
      @credential = credential
      @tracked = tracked.map(&:dup)
      @limits = limits
      @vibe_path = vibe_path
      @headless_argv = headless_argv
      @git_status = +"".b
      @calls = []
      @headless_calls = []
    end

    # Records one exact call and returns a synthetic result or raises on surprise.
    def run(argv, cwd:, env:, seconds:)
      call = { argv: argv.dup, cwd: cwd, env: env.dup, seconds: seconds }
      @calls << call
      case File.basename(argv.first)
      when "git" then git(argv, call)
      when "vibe" then vibe(argv, call)
      else raise "unexpected executable: #{argv.first}"
      end
    end

    private

    # Builds one CommandRunner result with an optional synthetic wait status.
    def result(call, stdout: +"".b, stderr: +"".b, code: 0, timed_out: false,
               interrupted: false, stdout_truncated: false, stderr_truncated: false)
      VibeLauncher::CommandRunner::Result.new(
        argv: call[:argv], stdout: stdout, stderr: stderr,
        status: code.nil? ? nil : FakeStatus.new(code, nil), pid: 4_242,
        timed_out: timed_out, interrupted: interrupted,
        stdout_truncated: stdout_truncated, stderr_truncated: stderr_truncated
      )
    end

    # Emulates only the four exact read-only Git argv arrays used by the launcher.
    def git(argv, call)
      arguments = argv.drop(1)
      case arguments
      when ["rev-parse", "HEAD"]
        result(call, stdout: "#{@head}\n")
      when ["remote", "get-url", "origin"]
        result(call, stdout: "#{@remote}\n")
      when ["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all"]
        result(call, stdout: @git_status)
      when ["ls-files", "--stage", "-v", "-z"]
        output = @tracked.map do |entry|
          "H #{entry.fetch('mode')} #{'b' * 40} 0\t#{entry.fetch('path')}\0"
        end.join
        result(call, stdout: output.b)
      else
        raise "unexpected fake Git argv: #{argv.inspect}"
      end
    end

    # Emulates exact version/help argv and the independently expected headless argv.
    def vibe(argv, call)
      case argv
      when [@vibe_path, "--version"]
        result(call, stdout: "vibe #{VibeLauncher::VIBE_VERSION}\n")
      when [@vibe_path, "--help"]
        result(call, stdout: VibeLauncher::REQUIRED_HELP.join("\n") + "\n")
      else
        raise "unexpected fake Vibe argv: #{argv.inspect}" unless argv == @headless_argv

        headless(argv, call)
      end
    end

    # Returns one option value from a recorded headless argv.
    def option(argv, flag)
      index = argv.index(flag)
      index ? argv[index + 1] : nil
    end

    # Produces declared process results and file side effects without a child.
    def headless(argv, call)
      @headless_calls << call
      return result(call, code: nil, timed_out: true) if @mode == "timeout"
      return result(call, code: nil, interrupted: true) if @mode == "interrupt"
      return result(call, stdout: "[]\n") if @mode == "missing"
      if @mode == "large"
        return result(call, stderr: "x".b * VibeLauncher::CAPTURE_LIMIT, code: 1,
                      stderr_truncated: true)
      end
      if @mode == "utf8"
        directory = option(argv, "--output-dir")
        FileUtils.mkdir_p(directory)
        File.binwrite(File.join(directory, "export.json"), "\xFF".b)
        return result(call, stdout: "[]\n")
      end

      write_export(argv)
      File.write(File.join(option(argv, "--workdir"), "vibe-output.txt"), "disposable\n") if @mode == "success"
      if @mode == "index_drift"
        File.open(File.join(@repository, ".git", "index"), "a") { |file| file.write("drift") }
      end
      stderr = "fake stderr #{@credential}\n"
      return result(call, stdout: "[]\n", stderr: stderr, code: 1) if @mode == "auth"
      return result(call, stdout: "[]\n", stderr: stderr) if @mode == "bad_final"
      return result(call, stdout: "\xFF".b, stderr: stderr) if @mode == "final_utf8"

      text = "done\nverified"
      text = "done\e[31m" if @mode == "control_text"
      text = "done\tverified" if @mode == "tab_text"
      text = "\n\n" if @mode == "blank_text"
      result(call, stdout: final_history(text), stderr: stderr)
    end

    # Writes one strict export and its minimal session journal.
    def write_export(argv)
      directory = option(argv, "--output-dir")
      FileUtils.mkdir_p(directory)
      value = export_value
      File.binwrite(File.join(directory, "export.json"), JSON.pretty_generate(value))
      return unless value["journal_dir"]

      journal = File.join(directory, value["journal_dir"])
      FileUtils.mkdir_p(journal)
      File.write(File.join(journal, "meta.json"), JSON.generate("session_id" => value["session_id"]))
    end

    # Builds the pinned successful or auth-failure export for the fake mode.
    def export_value
      finished = @mode != "auth"
      now = Time.now.utc.iso8601
      value = {
        "outcome" => finished ? "finished" : "config_error",
        "stop_reason" => nil,
        "error" => finished ? nil : { "message" => "fake auth failure", "code" => "invalid_api_key" },
        "session_id" => finished ? "fake-session" : nil,
        "usage" => finished ? {
          "input_tokens" => 10, "output_tokens" => 5,
          "cached_input_tokens" => 0, "total_tokens" => 15
        } : nil,
        "cost_usd" => finished ? 0.001 : nil,
        "steps" => finished ? 1 : 0,
        "config" => effective_config,
        "schema_version" => 1,
        "vibe_version" => VibeLauncher::VIBE_VERSION,
        "journal_dir" => finished ? "session" : nil,
        "started_at" => now,
        "ended_at" => now,
        "limits" => {
          "max_turns" => @limits["max_turns"], "max_price" => @limits["max_price_usd"],
          "max_tokens" => @limits["max_tokens"], "time_limit_s" => @limits["time_limit_seconds"]
        },
        "exit_code" => finished ? 0 : 1
      }
      value["schema_version"] = 2 if @mode == "schema"
      value["unexpected"] = true if @mode == "unknown_field"
      value["config"]["enable_mcp"] = true if @mode == "drift"
      value["config"]["providers"] = "bad" if @mode == "bad_types"
      value["config"]["experimental_enable_sandbox"] = true if @mode == "sandbox_flag"
      value["config"]["sandbox"] = {} if @mode == "sandbox_visible"
      value["config"]["headless_keep_processes"] = true if @mode == "retains_processes"
      value["config"].delete("headless_keep_processes") if @mode == "retention_missing"
      value["config"]["models"] = value["config"]["models"].values if @mode == "models_array"
      value["config"]["models"]["h03-pinned"]["alias"] = "other" if @mode == "model_alias_drift"
      value["warnings"] = [{ "message" => "fake warning", "source" => nil }] if @mode == "warning"
      if @mode == "denied_tool"
        value["warnings"] = [JSON.parse(File.binread(File.join(__dir__, "fixtures", "denied_tool.json"))).fetch("warning")]
      end
      value["subagents"] = [{ "id" => "forbidden" }] if @mode == "subagent"
      value
    end

    # Builds the expected pinned generic-provider effective config.
    def effective_config
      value = {
        "strict_config" => true, "active_model" => "h03-pinned",
        "allowed_models" => ["mistral-large-4-0"], "default_approval_policy" => "accept-edits",
        "bypass_tool_permissions" => false,
        "enabled_tools" => VibeLauncher::ALLOWED_TOOLS,
        "disabled_tools" => VibeLauncher::DISABLED_TOOLS,
        "outside_workdir" => "deny", "api_retry_max_elapsed_time" => 0.0,
        "output_limit_retries" => 0, "compaction_reasoning_limit_tokens" => 0,
        "agent_max_output_tokens" => 1024, "compaction_max_output_tokens" => 1024,
        "experiments" => { "enable" => false },
        "session_logging" => { "enabled" => true, "generate_titles" => false },
        "providers" => [{
          "name" => "mistral", "api_base" => "https://api.mistral.ai/v1",
          "api_key_env_var" => "H03_TEST_API_KEY", "backend" => "generic",
          "credential_command" => [], "extra_headers" => {}, "env_http_headers" => {}
        }],
        "models" => { "h03-pinned" => {
          "alias" => "h03-pinned", "name" => "mistral-large-4-0", "provider" => "mistral",
          "max_context_length" => 8192, "max_output_tokens" => 1024,
          "input_price" => 2.0, "output_price" => 6.0, "cached_input_price" => 0.5,
          "supports_images" => false, "thinking" => "off"
        } },
        "tools" => {}
      }
      VibeLauncher::FALSE_CONFIG_KEYS.each { |key| value[key] = false }
      VibeLauncher::ALLOWED_TOOLS.each do |tool|
        value["tools"][tool] = { "permission" => "always", "outside_workdir" => "deny" }
      end
      %w[bash git_bash powershell].each do |tool|
        value["tools"][tool] = { "permission" => "never" }
      end
      value
    end

    # Builds one minimal valid completed assistant history array.
    def final_history(text)
      now = Time.now.utc.iso8601
      effect_names = %w[file_system.read_file file_system.write_file file_system.edit]
      effect_names << "other.read_file" if @mode == "unapproved_tool"
      effect_names << "read_file" if @mode == "bare_tool"
      effects = effect_names.map { |name| { "type" => "effect", "toolName" => name } }
      effects << { "type" => "process" } if @mode == "forbidden_effect"
      if @mode == "denied_tool"
        effects << JSON.parse(File.binread(File.join(__dir__, "fixtures", "denied_tool.json"))).fetch("effect")
      end
      JSON.generate([
        { "type" => "message", "role" => "user", "content" => [] },
        *effects,
        {
          "id" => "assistant-1", "sessionId" => "fake-session", "turnId" => "turn-1",
          "createdAt" => now, "updatedAt" => now, "generationStatus" => "completed",
          "type" => "message", "role" => "assistant",
          "content" => [{ "type" => "text", "text" => text }]
        }
      ])
    end
  end

  # Builds an isolated source tree and dummy executables that are never run.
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
    @fake_git = dummy_executable("git")
    @fake_vibe = dummy_executable("vibe")
    @tracked = [
      { "path" => "README.md", "mode" => "100644" },
      { "path" => "lib/source.rb", "mode" => "100644" }
    ]
    @sequence = 0
  end

  # Removes only this test's temporary directory.
  def teardown
    FileUtils.remove_entry(@root) if @root && File.directory?(@root)
  end

  # Default mode performs fake preflight but never starts headless inference.
  def test_preflight_has_no_inference_and_preserves_source
    before = source_digest
    run = run_launcher("success", execute: false)
    assert_equal 0, run[:code], run[:err]
    assert_equal "preflight_ok", run[:result]["status"]
    assert_equal 0, run[:result]["inference_attempts"]
    assert_empty run[:runner].headless_calls
    assert_equal before, source_digest
    assert_equal "fake source\n", File.read(File.join(run[:evidence], "workspace", "README.md"))
    assert_equal 0o600, File.stat(File.join(run[:evidence], "workspace", "README.md")).mode & 0o777
    refute_empty run[:result]["argv"]
    assert_empty run[:result]["argv"] & VibeLauncher::FORBIDDEN_ARGV
    refute_includes run[:result]["argv"], "task"
    config = File.read(File.join(run[:evidence], "home", ".vibe", "config.toml"))
    assert_includes config, "experimental_enable_sandbox = false"
    assert_includes config, "headless_keep_processes = false"
    refute_includes config, "auto_compact_threshold"
  end

  # Refuses direct and ancestor evidence-parent symlinks before creating files or invoking commands.
  def test_symlinked_evidence_parent_and_ancestor_are_refused
    outside = File.join(@root, "outside")
    nested = File.join(outside, "nested")
    FileUtils.mkdir_p(nested)
    sentinel = File.join(nested, "sentinel.txt")
    File.write(sentinel, "protected\n")
    link = File.join(@root, "evidence-parent-link")
    File.symlink(outside, link)
    before = source_digest

    [File.join(link, "evidence"), File.join(link, "nested", "evidence")].each do |evidence|
      run = run_launcher("success", execute: false, evidence: evidence)
      assert_equal 2, run[:code], run[:err]
      assert_includes run[:err], "evidence_dir parent must be a nonsymlink realpath"
      assert_nil run[:result]
      assert_empty run[:runner].calls
      refute File.exist?(evidence)
      assert_equal ["nested"], Dir.children(outside)
      assert_equal ["sentinel.txt"], Dir.children(nested)
      assert_equal "protected\n", File.read(sentinel)
      assert_equal before, source_digest
    end
  end

  # Exact approved argv, isolated environment, one successful attempt and redaction.
  def test_execute_success_has_exact_argv_environment_and_redaction
    before = source_digest
    run = run_launcher("success", execute: true)
    assert_equal 0, run[:code], run[:err]
    assert_equal "success", run[:result]["status"]
    assert_equal 1, run[:result]["inference_attempts"]
    assert_equal 1, run[:runner].headless_calls.length
    call = run[:runner].headless_calls.first
    assert_equal run[:expected_argv], call[:argv]
    assert_equal File.join(run[:evidence], "workspace"), call[:cwd]
    assert_equal run[:result]["environment_keys"], call[:env].keys.sort
    assert_equal @credential, call[:env]["H03_TEST_API_KEY"]
    refute_includes call[:env].keys, "UNRELATED_SECRET"
    assert_equal before, source_digest
    assert_equal "done\nverified", File.read(File.join(run[:evidence], "final-response.txt"))
    assert_file_tree_excludes_credential(run[:evidence])
    assert_includes File.read(File.join(run[:evidence], "run.stderr")), "[REDACTED_H03_CREDENTIAL]"
    assert_equal ["run.stderr"], run[:result]["redactions"]
    verify_artifact_hashes(run[:result], run[:evidence])
  end

  # Any argv difference refuses execution before the headless call.
  def test_approval_argv_mismatch_fails_closed
    run = run_launcher("success", execute: true) do |authorization, _runner|
      authorization["approval"]["approved_argv"][-1] = "different"
    end
    assert_equal 2, run[:code]
    assert_equal "failed", run[:result]["status"]
    assert_equal 0, run[:result]["inference_attempts"]
    assert_empty run[:runner].headless_calls
    assert_includes run[:result]["errors"].join("\n"), "approved argv differs"
  end

  # Missing operator credential also refuses execution before inference.
  def test_missing_credential_fails_before_inference
    run = run_launcher("success", execute: true, credential: nil)
    assert_equal 2, run[:code]
    assert_equal 0, run[:result]["inference_attempts"]
    assert_empty run[:runner].headless_calls
    assert_includes run[:result]["errors"].join("\n"), "credential is missing"
  end

  # Auth failure is returned as evidence with exactly one attempt and no retry.
  def test_auth_failure_has_exactly_one_attempt
    run = run_launcher("auth", execute: true)
    assert_equal 1, run[:code]
    assert_equal "failed", run[:result]["status"]
    assert_equal 1, run[:result]["inference_attempts"]
    assert_equal 1, run[:runner].headless_calls.length
    assert_equal "config_error", run[:result]["export"]["outcome"]
    assert_file_tree_excludes_credential(run[:evidence])
  end

  # An injected timeout result is recorded with its independent requested deadline.
  def test_timeout_result_is_recorded_without_retry
    run = run_launcher("timeout", execute: true,
                       limits: { "time_limit_seconds" => 0.1, "wall_clock_seconds" => 0.4 })
    assert_equal 124, run[:code]
    assert_equal true, run[:result]["process"]["timed_out"]
    assert_equal 1, run[:runner].headless_calls.length
    assert_equal 0.4, run[:runner].headless_calls.first[:seconds]
  end

  # An injected interrupt result is recorded without testing OS signal delivery.
  def test_interrupt_result_is_recorded_without_retry
    run = run_launcher("interrupt", execute: true)
    assert_equal 130, run[:code]
    assert_equal "interrupted", run[:result]["status"]
    assert_equal true, run[:result]["process"]["interrupted"]
    assert_equal 1, run[:runner].headless_calls.length
  end

  # Missing, unknown-version, unknown-field and invalid-UTF-8 exports fail closed.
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
      assert_equal 1, run[:runner].headless_calls.length, mode
    end
  end

  # Config drift, warnings, subagents, bad output and source drift are rejected.
  def test_semantic_evidence_failures_are_not_accepted
    %w[drift warning subagent bad_final bad_types final_utf8 index_drift].each do |mode|
      run = run_launcher(mode, execute: true)
      assert_equal 2, run[:code], mode
      assert_equal "failed", run[:result]["status"], mode
      assert_equal 1, run[:runner].headless_calls.length, mode
    end
  end

  # The pinned Vibe 3.2.9 export contract rejects sandbox visibility, retention,
  # model shape/alias drift, unapproved tools/effects, and invalid assistant text.
  def test_vibe_3_2_9_contract_drift_is_rejected
    {
      "sandbox_flag" => "effective config drift: sandbox visibility",
      "sandbox_visible" => "effective config drift: sandbox visibility",
      "retains_processes" => "effective config drift: headless_keep_processes",
      "retention_missing" => "effective config drift: headless_keep_processes",
      "models_array" => "effective config drift: models type",
      "model_alias_drift" => "effective config drift: models type",
      "unapproved_tool" => "unapproved tool in final output",
      "bare_tool" => "unapproved tool in final output",
      "forbidden_effect" => "forbidden effect in final output",
      "control_text" => "invalid assistant text",
      "tab_text" => "invalid assistant text",
      "blank_text" => "empty final response"
    }.each do |mode, message|
      run = run_launcher(mode, execute: true)
      assert_equal 2, run[:code], mode
      assert_equal "failed", run[:result]["status"], mode
      assert_includes run[:result]["errors"].join("\n"), message, mode
      assert_equal 1, run[:runner].headless_calls.length, mode
    end
  end

  # Uses the retained denied-effect shape, not an invented success flag. A
  # matching warning is retained while actual/uncertain execution still refuses.
  def test_denied_tool_is_accepted_only_with_corroborated_no_execution
    fixture = JSON.parse(File.binread(File.join(__dir__, "fixtures", "denied_tool.json")))
    warning = fixture.fetch("warning")
    history = [fixture.fetch("effect"),
               { "id" => "assistant-1", "sessionId" => "fake-session", "turnId" => "turn-1",
                 "createdAt" => 1, "updatedAt" => 2, "generationStatus" => "completed",
                 "type" => "message", "role" => "assistant",
                 "content" => [{ "type" => "text", "text" => "Host tests NOT RUN." }] }]
    parse = ->(entries, warnings) { VibeLauncher::FinalResponse.parse(JSON.generate(entries), warnings: warnings) }
    assert_equal "Host tests NOT RUN.", parse.call(history, [warning])

    # Confined mode changes the execution allowlist, not the denial contract.
    confined_tools = VibeLauncher::FINAL_RESPONSE_TOOLS + ["file_system.bash"]
    check_projected_effects(history.last, parse, confined_tools)
    assert_raises(VibeLauncher::Error) do
      VibeLauncher::FinalResponse.parse(JSON.generate(history), warnings: [warning], allowed_tools: confined_tools)
    end
    disabled_history = JSON.parse(JSON.generate(history).gsub("file_system.bash", "file_system.git_bash"))
    disabled_warning = JSON.parse(JSON.generate(warning).gsub("file_system.bash", "file_system.git_bash"))
    assert_equal "Host tests NOT RUN.", VibeLauncher::FinalResponse.parse(
      JSON.generate(disabled_history), warnings: [disabled_warning], allowed_tools: confined_tools)
    executed_history = [{ "type" => "effect", "toolName" => "file_system.bash" }, history.last]
    assert_equal "Host tests NOT RUN.", VibeLauncher::FinalResponse.parse(
      JSON.generate(executed_history), allowed_tools: confined_tools)
    assert_raises(VibeLauncher::Error) { parse.call(executed_history, []) }

    run = run_launcher("denied_tool", execute: true)
    assert_equal 0, run[:code]
    assert_equal "success", run[:result]["status"]
    assert_equal [warning], run[:result].dig("export", "warnings")
    assert_equal 1, run[:runner].headless_calls.length
    assert File.file?(File.join(run[:evidence], "final-response.txt"))

    assert_raises(VibeLauncher::Error) { parse.call(history, []) }
    assert_raises(VibeLauncher::Error) { parse.call(history, [warning, warning]) }
    assert_raises(VibeLauncher::Error) { parse.call(history.drop(1), [warning]) }
    assert_raises(VibeLauncher::Error) { parse.call(history, [warning.merge("source" => "other")]) }
    assert_raises(VibeLauncher::Error) { parse.call(history, [warning.merge("message" => "other")]) }

    [
      ->(effect) { effect["state"]["status"] = "completed" },
      ->(effect) { effect["state"]["durationMs"] = 1 },
      ->(effect) { effect["state"]["output"]["content"] = ["unexpected output"] },
      ->(effect) { effect["state"]["output"]["_meta"]["approval"]["decision"] = "allow" },
      ->(effect) { effect["state"].delete("approvalSource") },
      ->(effect) { effect["state"]["display"]["success"] = true },
      ->(effect) { effect["detail"]["other"] = { "toolName" => "file_system.bash" } },
      ->(effect) { effect["detail"]["other"] = { "type" => "process" } }
    ].each do |mutate|
      altered = JSON.parse(JSON.generate(history))
      mutate.call(altered.first)
      assert_raises(VibeLauncher::Error) { parse.call(altered, [warning]) }
    end
  end

  # Oversized streams are bounded and treated as failed evidence, not success.
  def test_capture_truncation_fails_closed
    run = run_launcher("large", execute: true)
    assert_equal 2, run[:code]
    assert_equal true, run[:result]["process"]["stderr_truncated"]
    assert_equal VibeLauncher::CAPTURE_LIMIT, File.size(File.join(run[:evidence], "run.stderr"))
    assert_includes run[:result]["errors"].join("\n"), "capture truncated"
  end

  # Dirty source state refuses the run before Vibe preflight or inference.
  def test_dirty_source_is_refused
    run = run_launcher("success", execute: true) do |_authorization, runner|
      runner.git_status = " M README.md\0"
    end
    assert_equal 2, run[:code]
    assert_includes run[:result]["errors"].join("\n"), "not clean"
    assert_empty run[:runner].headless_calls
    assert_empty run[:runner].calls.select { |call| File.basename(call[:argv].first) == "vibe" }
  end

  # A tracked symlink is refused rather than copied or followed.
  def test_tracked_symlink_is_refused
    File.symlink("README.md", File.join(@repository, "link.md"))
    run = run_launcher("success", execute: true) do |_authorization, runner|
      runner.tracked << { "path" => "link.md", "mode" => "100644" }
    end
    assert_equal 2, run[:code]
    assert_includes run[:result]["errors"].join("\n"), "not a regular file"
    assert_empty run[:runner].headless_calls
  end

  # Project instruction context is refused because prompt replacement is not a boundary.
  def test_project_agents_file_is_refused
    File.write(File.join(@repository, "AGENTS.md"), "untrusted project context\n")
    run = run_launcher("success", execute: true) do |_authorization, runner|
      runner.tracked << { "path" => "AGENTS.md", "mode" => "100644" }
    end
    assert_equal 2, run[:code]
    assert_includes run[:result]["errors"].join("\n"), "unsafe repository path"
    assert_empty run[:runner].headless_calls
  end

  # Exact-byte approval copies and records the root project instruction file.
  def test_approved_agents_file_is_copied_and_recorded
    content = "operator approved project context\n"
    File.write(File.join(@repository, "AGENTS.md"), content)
    approval = { "path" => "AGENTS.md", "sha256" => Digest::SHA256.hexdigest(content) }
    before = source_digest
    run = run_launcher("success", execute: false) do |authorization, runner|
      authorization["approved_agents_md"] = approval
      runner.tracked << { "path" => "AGENTS.md", "mode" => "100644" }
    end
    assert_equal 0, run[:code], run[:err]
    assert_equal "preflight_ok", run[:result]["status"]
    assert_equal 0, run[:result]["inference_attempts"]
    assert_empty run[:runner].headless_calls
    assert_equal before, source_digest
    workspace_file = File.join(run[:evidence], "workspace", "AGENTS.md")
    assert_equal content, File.read(workspace_file)
    assert_equal 0o600, File.stat(workspace_file).mode & 0o777
    artifact = File.join(run[:evidence], "approved-agents-md.json")
    assert_equal approval, JSON.parse(File.read(artifact))
    verify_artifact_hashes(run[:result], run[:evidence])
  end

  # Changing approved instruction bytes refuses the run before Vibe startup.
  def test_approved_agents_file_hash_mismatch_is_refused
    File.write(File.join(@repository, "AGENTS.md"), "changed context\n")
    run = run_launcher("success", execute: false) do |authorization, runner|
      authorization["approved_agents_md"] = { "path" => "AGENTS.md", "sha256" => "0" * 64 }
      runner.tracked << { "path" => "AGENTS.md", "mode" => "100644" }
    end
    assert_equal 2, run[:code]
    assert_includes run[:result]["errors"].join("\n"), "approved AGENTS.md SHA-256 mismatch"
    assert_empty run[:runner].calls.select { |call| File.basename(call[:argv].first) == "vibe" }
    assert_empty run[:runner].headless_calls
  end

  # The instruction approval cannot be repurposed for credential files.
  def test_agents_approval_cannot_allow_env
    run = run_launcher("success", execute: false) do |authorization, _runner|
      authorization["approved_agents_md"] = { "path" => ".env", "sha256" => "0" * 64 }
    end
    assert_equal 2, run[:code]
    assert_nil run[:result]
    assert_includes run[:err], "approved AGENTS.md path must be AGENTS.md"
    assert_empty run[:runner].headless_calls
  end

  # Approval does not make an untracked instruction file part of the source.
  def test_approved_agents_file_must_be_tracked
    content = "operator approved project context\n"
    File.write(File.join(@repository, "AGENTS.md"), content)
    run = run_launcher("success", execute: false) do |authorization, _runner|
      authorization["approved_agents_md"] = {
        "path" => "AGENTS.md", "sha256" => Digest::SHA256.hexdigest(content)
      }
    end
    assert_equal 2, run[:code]
    assert_includes run[:result]["errors"].join("\n"), "approved AGENTS.md is not tracked"
    assert_empty run[:runner].calls.select { |call| File.basename(call[:argv].first) == "vibe" }
    assert_empty run[:runner].headless_calls
  end

  # Unknown authorization fields fail before creating an evidence directory.
  def test_unknown_authorization_field_is_refused
    run = run_launcher("success", execute: true) { |authorization, _runner| authorization["unknown"] = true }
    assert_equal 2, run[:code]
    assert_nil run[:result]
    assert_empty run[:runner].headless_calls
    assert_includes run[:err], "missing or unknown fields"
  end

  private

  # Check both tool policies against one synthetic assistant response. Missing
  # or contradictory evidence must raise even for an enabled Bash tool.
  def check_projected_effects(assistant, parse, confined_tools)
    effects, warnings = ToolEvidence.attempt
    response = effects + [assistant]
    assert_equal "Host tests NOT RUN.", parse.call(response, warnings.reverse)
    [warnings.drop(1), warnings + [warnings.last], warnings.drop(1) + [warnings.last],
     warnings.drop(1) + [warnings.first.merge("source" => "other")]].each do |wrong|
      assert_raises(VibeLauncher::Error) { parse.call(response, wrong) }
    end
    assert_raises(VibeLauncher::Error) { parse.call([assistant.merge("source" => effects.first)], []) }

    confined = ->(entries, notices) do
      VibeLauncher::FinalResponse.parse(JSON.generate(entries), warnings: notices, allowed_tools: confined_tools)
    end
    assert_equal "Host tests NOT RUN.", confined.call(response, warnings)
    [
      ->(effect) { effect["state"]["output"]["connectorNoticeCount"] = 1 },
      ->(effect) { effect["state"]["output"].delete("connectorNoticeCount") },
      ->(effect) { effect["state"]["output"]["connectorNoticeCount"] = 0.0 },
      ->(effect) { effect["state"]["output"]["mode"] = "details" },
      ->(effect) { effect["detail"]["input"]["mode"] = effect["state"]["output"]["mode"] = "all_connector_capabilities" },
      ->(effect) { effect["detail"]["mcpApp"] = { "kind" => "connector" } },
      ->(effect) { effect["detail"]["display"]["other"] = { "toolName" => "other" } },
      ->(effect) { effect["state"]["status"] = "running" },
      ->(effect) { effect["state"]["decision"] = "execute" }
    ].each do |mutate|
      effect = ToolEvidence.discovery("best_match")
      mutate.call(effect)
      assert_raises(VibeLauncher::Error) { parse.call([effect, assistant], []) }
    end
    [
      ->(effect) { effect["title"] = "other" },
      ->(effect) { effect["generationStatus"] = "running" },
      ->(effect) { effect["state"]["decision"] = "execute" },
      ->(effect) { effect["state"]["display"]["message"] = "executed" },
      ->(effect) { effect["state"]["output"]["_meta"]["approval"]["approvalSource"] = "never" },
      ->(effect) { effect["state"]["output"]["error"]["retryable"] = true },
      ->(effect) { effect["state"]["outputText"] = "executed" },
      ->(effect) { effect["state"].delete("durationMs") },
      ->(effect) { effect["detail"]["input"]["extra"] = { "type" => "subagent" } }
    ].each do |mutate|
      effect, notice = ToolEvidence.denial(ToolEvidence::CALLBACK)
      mutate.call(effect)
      [[], [notice]].each do |notices|
        assert_raises(VibeLauncher::Error) { confined.call([effect, assistant], notices) }
      end
    end
    effect, notice = ToolEvidence.denial(ToolEvidence::OUTSIDE + " other reason")
    assert_raises(VibeLauncher::Error) { confined.call([effect, assistant], [notice]) }
    duplicate = JSON.generate(response).sub('"connectorNoticeCount":0', '"connectorNoticeCount":1,"connectorNoticeCount":0')
    assert_raises(VibeLauncher::Error) { VibeLauncher::FinalResponse.parse(duplicate, warnings: warnings) }
    %w[process subagent background_process].each do |kind|
      effect = { "type" => "effect", "detail" => { "kind" => kind, "toolName" => "file_system.bash" } }
      assert_raises(VibeLauncher::Error) { confined.call([effect, assistant], []) }
    end
  end

  # Writes one non-executed dummy file with an executable mode and pinned digest.
  def dummy_executable(name)
    path = File.join(@fake_bin, name)
    File.write(path, "dummy #{name}; the in-process fake runner never executes this file\n")
    File.chmod(0o700, path)
    path
  end

  # Runs one launcher with strict authority, a fake runner, and an optional evidence path.
  def run_launcher(mode, execute:, limits: {}, credential: @credential, evidence: nil)
    @sequence += 1
    evidence ||= File.join(@root, "evidence-#{@sequence}-#{mode}")
    authorization = authorization(evidence, mode, execute, limits)
    authorization["approval"]["approved_argv"] = expected_argv(evidence, authorization).map do |argument|
      argument.gsub(evidence, "${evidence_dir}")
    end if execute
    runner = FakeRunner.new(
      repository: @repository, head: @head, remote: @remote, mode: mode,
      credential: @credential, tracked: @tracked, limits: authorization["limits"],
      vibe_path: File.realpath(@fake_vibe), headless_argv: expected_argv(evidence, authorization)
    )
    yield authorization, runner if block_given?
    authorization_path = File.join(@root, "authorization-#{@sequence}.json")
    File.write(authorization_path, JSON.pretty_generate(authorization))
    out = StringIO.new
    err = StringIO.new
    env = { "PATH" => "/usr/bin:/bin", "UNRELATED_SECRET" => "must-not-leak" }
    env["H03_TEST_API_KEY"] = credential if credential
    launcher = VibeLauncher::Launcher.new(
      authorization_path: authorization_path, evidence_dir: evidence,
      execute: execute, env: env, runner: runner, out: out, err: err
    )
    code = launcher.run
    result_path = File.join(evidence, "result.json")
    {
      code: code, result: File.file?(result_path) ? JSON.parse(File.read(result_path)) : nil,
      evidence: evidence, out: out.string, err: err.string, runner: runner,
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
        "vibe" => {
          "path" => File.realpath(@fake_vibe), "sha256" => Digest::SHA256.file(@fake_vibe).hexdigest,
          "version" => "3.2.9"
        }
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
        "environment" => execute ? "Ruby Minitest with in-process fake runner; no inference" : "",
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
