# frozen_string_literal: true

# Explicit standalone offline public-entry journey. All Git writes occur only
# under a fresh synthetic directory; the only "Vibe" executable is local Ruby.
# Run from the real ACT checkout with its normal pinned agent-skills available.
require "minitest/autorun"
require "stringio"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../../lib/agent_coding_tool"
require_relative "../../../lib/agent_coding_tool/native_vibe_worker"
require_relative "fixtures/tool_evidence"

class NativeVibeLaunchTest < Minitest::Test
  ROOT = File.realpath(File.expand_path("../../..", __dir__))
  MODEL = AgentCodingTool::NativeVibeWorker::MODEL
  EXPLICIT_LIMITS = { "max_turns" => 8, "max_tokens" => 50_000, "max_price_usd" => 0.03,
                      "time_limit_seconds" => 20, "wall_clock_seconds" => 30 }.freeze
  LIMIT_FLAGS = { "max_turns" => "--max-turns", "max_tokens" => "--max-tokens",
                  "max_price_usd" => "--max-price", "time_limit_seconds" => "--time-limit" }.freeze

  # Runs only synthetic fixture Git operations and reports exact failures.
  def git(cwd, *arguments)
    out, err, status = Open3.capture3("git", *arguments, chdir: cwd)
    assert status.success?, err
    out.strip
  end

  # Calls the real public argument parser and launcher, not a fake launcher.
  def cli(*arguments)
    out, err = StringIO.new, StringIO.new
    code = AgentCodingTool::CLI.run(arguments, root: ROOT, data_root: @data, out: out, err: err)
    [code, out.string, err.string]
  end

  # Builds three disjoint synthetic repositories and prepared ACTD state.
  # Only the actual pinned coding skill is read from the operator's checkout.
  def fixture(manual_overlap: false)
    Dir.mktmpdir("act-vibe-native-") do |temp|
      @old_home = ENV["HOME"]
      @root = File.realpath(temp)
      @data = File.join(@root, "data")
      FileUtils.mkdir_p(File.join(@data, "tasks"))
      repositories = {}
      @scopes = {}
      @parents = {}
      %w[alpha beta reader].each do |name|
        path = File.join(@root, name)
        remote = File.join(@root, "#{name}.git")
        Dir.mkdir(path)
        git(path, "init", "-b", "main")
        git(path, "config", "user.name", "Synthetic ACT")
        git(path, "config", "user.email", "synthetic@example.invalid")
        git(path, "config", "commit.gpgsign", "false")
        git(path, "config", "core.hooksPath", "/dev/null")
        File.write(File.join(path, "file.txt"), "before #{name}\n")
        if name == "alpha"
          File.write(File.join(path, "config.json"), "synthetic private configuration; do not copy\n")
          File.write(File.join(path, ".env"), "SYNTHETIC_ONLY=not-a-real-secret\n")
        end
        git(path, "add", "-A")
        git(path, "commit", "-m", "synthetic baseline")
        git(@root, "init", "--bare", "-b", "main", remote)
        git(path, "remote", "add", "origin", remote)
        git(path, "push", "-u", "origin", "main")
        access = name == "reader" ? "read_only" : "write"
        repositories[name] = { "path" => path, "access" => access }
        @scopes[name] = { "remote_url" => remote, "paths" => name == "alpha" ? ["*"] : ["file.txt"],
                          "new_paths" => name == "beta" ? ["generated/"] : [] }
        @parents[name] = path
      end
      File.write(File.join(@data, "config.yml"), YAML.dump("repo_root" => @root, "worktree_root" => File.join(@root, "worktrees")))
      File.write(File.join(@data, "tasks", "T.yml"), YAML.dump(
        "id" => "T", "title" => "Synthetic native Vibe task", "repositories" => repositories,
        "depends_on" => [], "goal" => "Change the two writer files.", "constraints" => ["No host writes by worker."],
        "acceptance" => ["Host review only."]))
      if manual_overlap
        sibling = YAML.safe_load_file(File.join(@data, "tasks", "T.yml")).merge("id" => "OTHER")
        File.write(File.join(@data, "tasks", "OTHER.yml"), YAML.dump(sibling))
        %w[prepare start].each do |operation|
          code, _out, err = cli(operation, "OTHER")
          assert_equal 0, code, err
        end
      end
      code, _out, err = cli("prepare", "T")
      assert_equal 0, code, err
      @state = YAML.safe_load_file(File.join(@data, "state", "T.yml"))
      ENV["HOME"] = File.join(@root, "operator-home")
      FileUtils.mkdir_p(File.join(ENV.fetch("HOME"), ".vibe"), mode: 0o700)
      @policy_path = File.join(ENV.fetch("HOME"), ".vibe", ".env")
      yield
    ensure
      @old_home ? ENV["HOME"] = @old_home : ENV.delete("HOME")
    end
  end

  # Constructs an independent fake effective configuration matching the pinned
  # export contract, not the native adapter's validation outcome.
  def effective_config
    config = {
      "strict_config" => true, "active_model" => MODEL.fetch("alias"),
      "allowed_models" => [MODEL.fetch("name")], "default_approval_policy" => "accept-edits",
      "bypass_tool_permissions" => false, "enabled_tools" => %w[read_file write_file edit],
      "disabled_tools" => %w[bash git_bash powershell web_search fetch subagent background_process skill],
      "outside_workdir" => "deny", "api_retry_max_elapsed_time" => 0.0, "output_limit_retries" => 0,
      "compaction_reasoning_limit_tokens" => 0, "agent_max_output_tokens" => 256_000,
      "compaction_max_output_tokens" => 256_000, "experiments" => { "enable" => false },
      "session_logging" => { "enabled" => true, "generate_titles" => false },
      "providers" => [{ "name" => "mistral", "api_base" => MODEL.fetch("api_base"),
                        "api_key_env_var" => "H03_ACT_API_KEY", "backend" => "generic",
                        "credential_command" => [], "extra_headers" => {}, "env_http_headers" => {} }],
      "models" => { MODEL.fetch("alias") => {
        "alias" => MODEL.fetch("alias"), "name" => MODEL.fetch("name"), "provider" => "mistral",
        "max_context_length" => 1_000_000, "max_output_tokens" => 256_000, "input_price" => 0.21,
        "output_price" => 0.6, "cached_input_price" => 0.025, "supports_images" => false, "thinking" => "off" } },
      "tools" => {}
    }
    VibeLauncher::FALSE_CONFIG_KEYS.each { |key| config[key] = false }
    %w[read_file write_file edit].each { |tool| config["tools"][tool] = { "permission" => "always", "outside_workdir" => "deny" } }
    %w[bash git_bash powershell].each { |tool| config["tools"][tool] = { "permission" => "never" } }
    config
  end

  # Installs one deterministic synthetic executable. It never contacts a
  # provider, never opens actual source roots, and has no production credentials.
  def fake_vibe(mode, limits)
    path = File.join(@root, "vibe")
    now = Time.now.utc.iso8601
    config = effective_config
    config["enable_mcp"] = true if mode == :bad_export
    export = {
      "outcome" => "finished", "stop_reason" => nil, "error" => nil, "session_id" => "fake-session",
      "usage" => { "input_tokens" => 10, "output_tokens" => 5, "cached_input_tokens" => 0, "total_tokens" => 15 },
      "cost_usd" => 0.001, "steps" => 3, "config" => config, "schema_version" => 1,
      "vibe_version" => "3.2.9", "journal_dir" => "session", "started_at" => now, "ended_at" => now,
      "limits" => { "max_turns" => limits["max_turns"], "max_tokens" => limits["max_tokens"],
                    "max_price" => limits["max_price_usd"], "time_limit_s" => limits["time_limit_seconds"] },
      "exit_code" => 0
    }
    export["limits"]["max_tokens"] = 50000 if mode == :unexpected_limit
    final = [
      { "type" => "effect", "toolName" => "file_system.read_file" },
      { "type" => "effect", "toolName" => "file_system.write_file" },
      { "id" => "assistant-1", "sessionId" => "fake-session", "turnId" => "turn-1",
        "createdAt" => now, "updatedAt" => now, "generationStatus" => "completed", "type" => "message",
        "role" => "assistant", "content" => [{ "type" => "text", "text" => "Synthetic candidate; host tests NOT RUN." }] }
    ]
    journal = [final[1]]
    if %i[denied_tool unapproved_execution].include?(mode)
      denied = JSON.parse(File.binread(File.join(__dir__, "fixtures", "denied_tool.json")))
      effects, warnings = ToolEvidence.attempt
      effects << denied.fetch("effect")
      export["warnings"] = warnings + [denied.fetch("warning")]
      journal.concat(ToolEvidence.journal(effects))
      final.insert(-2, *effects)
      if mode == :unapproved_execution
        final.insert(-2, { "type" => "effect", "generationStatus" => "completed",
                           "detail" => { "toolName" => "file_system.bash" }, "state" => { "status" => "completed" } })
      end
    end
    script = <<~CODE
      #!#{RbConfig.ruby}
      require "fileutils"
      require "json"
      if ARGV == ["--version"]
        puts "vibe 3.2.9"
        exit 0
      elsif ARGV == ["--help"]
        puts #{VibeLauncher::REQUIRED_HELP.join("\n").inspect}
        exit 0
      end
      abort "bad credential environment" unless ENV["H03_ACT_API_KEY"] == "synthetic-not-a-real-credential"
      abort "unexpected ambient credential" if ENV["MISTRAL_API_KEY"] || ENV["OPENAI_API_KEY"]
      def option(flag)
        ARGV.fetch(ARGV.index(flag) + 1)
      end
      #{LIMIT_FLAGS.map { |key, flag| limits[key].nil? ? "abort 'unexpected default limit' if ARGV.include?(#{flag.inspect})" :
                                         "abort 'wrong explicit limit' unless option(#{flag.inspect}) == #{limits[key].to_s.inspect}" }.join("\n")}
      cwd = option("--workdir")
      abort "not isolated" unless File.realpath(Dir.pwd) == cwd && !File.exist?(File.join(cwd, "alpha", ".git"))
      abort "input missing" unless File.read(File.join(cwd, "reader", "file.txt")) == "before reader\\n"
      abort "private config copied" if File.exist?(File.join(cwd, "alpha", "config.json")) || File.exist?(File.join(cwd, "alpha", ".env"))
      File.write(File.join(cwd, "alpha", "file.txt"), "after alpha\\n")
      File.write(File.join(cwd, "beta", "file.txt"), "after beta\\n")
      Dir.mkdir(File.join(cwd, "beta", "generated"))
      File.write(File.join(cwd, "beta", "generated", "new.txt"), "new file\\n")
      #{'File.write(File.join(cwd, "reader", "file.txt"), "forbidden")' if mode == :read_only_change}
      #{'File.write(File.join(cwd, "alpha", "unapproved.txt"), "forbidden")' if mode == :new_path}
      out = option("--output-dir")
      Dir.mkdir(out)
      Dir.mkdir(File.join(out, "session"))
      File.write(File.join(out, "session", "0000000000000001.jsonl"), #{journal.map { |row| JSON.generate(row) + "\n" }.join.inspect})
      File.write(File.join(out, "export.json"), #{JSON.generate(export).inspect})
      puts #{JSON.generate(final).inspect}
    CODE
    File.write(path, script)
    File.chmod(0o700, path)
    path
  end

  # Configures a private standing policy in a synthetic HOME only, then returns
  # the streamlined public command. No production authorization is usable here.
  def configure_policy(mode: :success, bad_argv: false, bad_host: false, bad_remote: false, task_defaults: false,
                       limits: {}, provider_cap: true)
    vibe = fake_vibe(mode, limits)
    git_path = File.realpath(ENV.fetch("PATH").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "git") }.find { |path| File.executable?(path) && File.file?(path) })
    executables = { "git" => { "path" => git_path, "sha256" => Digest::SHA256.file(git_path).hexdigest },
                    "vibe" => { "path" => vibe, "sha256" => Digest::SHA256.file(vibe).hexdigest, "version" => "3.2.9" } }
    runtime = %w[mistral_vibe-3.2.9.dist-info/RECORD mistralai_vibe_harness-0.1.53.dist-info/RECORD
                 mistralai_vibe_local_harness/vibe/adapters/generic/_openai_chat.py].to_h do |name|
      path = File.join(@root, "fake-runtime", name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "synthetic only\n")
      [path, Digest::SHA256.file(path).hexdigest]
    end
    argv = [vibe, "--workdir", "${workspace}", "--prompt-file", "${prompt_file}",
            "--system-prompt-file", "${system_prompt_file}", "--output-dir", "${export_dir}", "--output", "json",
            "--model", "mistral-5-0-flash", "--thinking", "off", "--approval-policy", "accept-edits",
            *LIMIT_FLAGS.flat_map { |key, flag| limits[key].nil? ? [] : [flag, limits[key].to_s] },
            *%w[read_file write_file edit].flat_map { |name| ["--enabled-tools", name] },
            *%w[bash git_bash powershell web_search fetch subagent background_process skill].flat_map { |name| ["--disabled-tools", name] }]
    argv << "--resume" if bad_argv
    value = {
      "schema" => "act-vibe-policy/v1", "host" => bad_host ? "wrong-fixture-host" : Socket.gethostname,
      "repositories" => bad_remote ? @scopes.merge("reader" => @scopes.fetch("reader").merge("remote_url" => "wrong")) : @scopes,
      "executables" => executables, "runtime_files" => runtime,
      "model" => MODEL, "limits" => limits,
      "approval" => { "environment" => "synthetic only", "approved_argv" => argv, "evidence" => ["synthetic fixture"],
                      "provider_spend_cap_verified" => provider_cap,
                      "independent_limits_verified" => true, "physical_no_shell_probes_passed" => true,
                      "real_execution_approved" => true }
    }
    value.delete("repositories") if task_defaults
    File.write(@policy_path, "MISTRAL_API_KEY=synthetic-not-a-real-credential\nACT_VIBE_POLICY_JSON=#{JSON.generate(value)}\n")
    File.chmod(0o600, @policy_path)
    ["launch", "T", "--vibe"]
  end

  # Reads the sole exact run; a missing/duplicate handoff fails the test.
  def handoff
    paths = Dir.glob("#{@data}-runs/T/*/handoff.json")
    assert_equal 1, paths.length
    JSON.parse(File.binread(paths.first))
  end

  # Ensures both writer patches, unchanged actual sources, real process evidence,
  # no publication, a retained journal and native delivery refusal.
  def test_public_entry_journey_two_writers
    fixture do
      command = configure_policy(task_defaults: true, mode: :denied_tool)
      code, out, err = cli(*command)
      assert_equal 0, code, "#{out}\n#{err}"
      report = handoff
      assert_equal "vibe", report.fetch("worker")
      assert_equal "exited", report.fetch("status")
      assert report.fetch("original_process_group_absent")
      assert_equal 1, report.dig("vibe_result", "inference_attempts")
      assert_equal Array.new(26, "file_system.bash"), report.dig("vibe_result", "export", "warnings").map { |warning| warning.fetch("source") }
      assert_equal true, report.fetch("final_valid")
      generated_path = File.join(report.fetch("fixture").fetch("path"), "vibe", "authorization.json")
      bytes = File.binread(generated_path)
      assert_equal report.fetch("vibe_authorization_sha256"), Digest::SHA256.hexdigest(bytes)
      refute_includes bytes, "synthetic-not-a-real-credential"
      generated = JSON.parse(bytes)
      assert generated.fetch("limits").values.all?(&:nil?)
      assert_empty generated.fetch("argv") & LIMIT_FLAGS.values
      assert_equal "T", generated.fetch("task_id")
      assert_equal report.fetch("invocation_id"), generated.fetch("invocation_id")
      assert_equal report.fetch("vibe_policy_sha256"), generated.fetch("policy_sha256")
      assert_equal ["file.txt"], generated.dig("repositories", "alpha", "files").keys
      assert_equal "prepared task default", generated.dig("repositories", "alpha", "scope_source")
      assert_empty generated.dig("repositories", "reader", "new_paths")
      run_dir = File.dirname(report.fetch("vibe_evidence_path"))
      AgentCodingTool::NativeVibeWorker.verify_retained!(report, run_dir)
      assert_equal %w[alpha beta], report.fetch("vibe_candidates").keys.sort
      report.fetch("vibe_candidates").each do |name, candidate|
        assert_equal candidate.fetch("sha256"), Digest::SHA256.file(candidate.fetch("path")).hexdigest
        assert_includes File.read(candidate.fetch("path")), "+++ b/file.txt"
        assert_equal "PASS", candidate.fetch("apply_check")
        assert_equal "NOT RUN", candidate.fetch("tests")
        git(report.fetch("workspaces").fetch(name), "apply", "--check", candidate.fetch("path"))
      end
      @parents.each do |name, path|
        assert_equal "before #{name}\n", File.read(File.join(path, "file.txt"))
        assert_equal "", git(path, "status", "--porcelain")
      end
      assert YAML.safe_load_file(File.join(@data, "state", "T.yml"))["started_at"]
      refute YAML.safe_load_file(File.join(@data, "state", "T.yml"))["result"]
      code, _out, err = cli("deliver", "T")
      assert_equal 2, code
      assert_includes err, "managed delivery unavailable"
      code, _out, _err = cli(*command)
      assert_equal 2, code
    end
  end

  # Full offline public-entry proof of explicit overlap, including the real
  # restricted adapter and candidate export against independent synthetic Git.
  def test_public_entry_explicit_manual_overlap
    fixture(manual_overlap: true) do
      command = configure_policy
      sibling_path = File.join(@data, "state", "OTHER.yml")
      sibling = File.binread(sibling_path)
      target_path = File.join(@data, "state", "T.yml")
      prepared = File.binread(target_path)
      code, _out, err = cli(*command)
      assert_equal 2, code, err
      assert_includes err, "act launch T --vibe --allow-write-collision"
      assert_equal prepared, File.binread(target_path)
      assert_empty Dir.glob("#{@data}-runs/T/*/handoff.json")

      code, out, err = cli(*command, "--allow-write-collision")
      assert_equal 0, code, "#{out}\n#{err}"
      saved = handoff
      assert_equal 1, saved.dig("vibe_result", "inference_attempts")
      assert_equal %w[alpha beta], saved.fetch("vibe_candidates").keys.sort
      authorization = saved.fetch("collision_authorization")
      assert_equal "explicit_permission", authorization.fetch("admission_basis")
      assert_equal ["OTHER"], authorization.fetch("unverified_manual_conflicts").map { |row| row.fetch("task_id") }
      assert_equal authorization, YAML.safe_load_file(target_path).dig("write_collision_override", "launch")
      assert_equal sibling, File.binread(sibling_path)
      @parents.each_value { |path| assert_equal "", git(path, "status", "--porcelain") }
      code, _out, err = cli("deliver", "T")
      assert_equal 2, code
      assert_includes err, "managed delivery unavailable"
    end
  end

  # No or foreign host policy refuses the public command before preparation,
  # reservation, or process launch. The fixture never touches the real HOME.
  def test_missing_or_wrong_host_policy_refuses_without_attempt
    fixture do
      code, _out, _err = cli("launch", "T", "--vibe")
      assert_equal 2, code
      assert_empty Dir.glob("#{@data}-runs/T/*/handoff.json")
      code, _out, _err = cli(*configure_policy(bad_host: true))
      assert_equal 2, code
      assert_empty Dir.glob("#{@data}-runs/T/*/handoff.json")
      refute YAML.safe_load_file(File.join(@data, "state", "T.yml"))["started_at"]
    end
  end

  # An omitted limit requires a separate standing provider-cap attestation.
  def test_no_provider_cap_refuses_before_attempt
    fixture do
      code, _out, err = cli(*configure_policy(provider_cap: false))
      assert_equal 2, code
      assert_includes err, "provider spending cap required"
      assert_empty Dir.glob("#{@data}-runs/T/*/handoff.json")
      refute YAML.safe_load_file(File.join(@data, "state", "T.yml"))["started_at"]
    end
  end

  # Explicit legacy limits remain supported without new default caps.
  def test_explicit_limits_remain_supported
    fixture do
      code, out, err = cli(*configure_policy(limits: EXPLICIT_LIMITS, provider_cap: false))
      assert_equal 0, code, "#{out}\n#{err}"
      report = handoff
      assert_equal "exited", report.fetch("status")
      generated = JSON.parse(File.binread(File.join(report.fetch("fixture").fetch("path"), "vibe", "authorization.json")))
      assert_equal EXPLICIT_LIMITS, generated.fetch("limits")
      assert_equal LIMIT_FLAGS.values.sort, (generated.fetch("argv") & LIMIT_FLAGS.values).sort
    end
  end

  # A wrong remote refuses before reservation. Retain the actual preflight
  # manifest, remove only owned clean worktrees, and allow a fresh preparation.
  # The CLI runs in this test's host PID, so only abandonment liveness is modeled.
  def test_wrong_repository_override_refuses_before_reservation
    fixture do
      code, _out, err = cli(*configure_policy(bad_remote: true))
      assert_equal 2, code
      assert_includes err, "Vibe policy repository remote mismatch"
      refute handoff["child_pid"]
      refute YAML.safe_load_file(File.join(@data, "state", "T.yml"))["started_at"]
      manifest = handoff.fetch("vibe_evidence_path")
      bytes = File.binread(manifest)
      recovery = AgentCodingTool::PreflightRecovery.new(data_root: @data, liveness: ->(*) { true })
      assert recovery.abandon("T").fetch("abandoned")
      assert_equal "preflight_abandoned", handoff.fetch("status")
      assert_equal "failed", YAML.safe_load_file(File.join(@data, "state", "T.yml")).dig("result", "outcome")
      code, _out, err = cli("prepare", "T", "--retry")
      assert_equal 0, code, err
      refute YAML.safe_load_file(File.join(@data, "state", "T.yml"))["result"]
      assert_equal bytes, File.binread(manifest)
    end
  end

  # Exact approval mismatch must fail before reservation or any model child.
  def test_wrong_argv_refuses_before_reservation
    fixture do
      code, _out, err = cli(*configure_policy(bad_argv: true))
      assert_equal 2, code
      assert_includes err, "approved argv differs"
      refute handoff["child_pid"]
      refute YAML.safe_load_file(File.join(@data, "state", "T.yml"))["started_at"]
    end
  end

  # Hunk data resembling a file header must never be rewritten by normalization.
  def test_root_relative_patch_preserves_header_like_hunk_text
    raw = "diff --git a/base/alpha/file.txt b/workspace/alpha/file.txt\n" \
          "--- a/base/alpha/file.txt\n+++ b/workspace/alpha/file.txt\n@@ -1 +1 @@\n" \
          "--- a/base/alpha/literal\n+after\n"
    patch = AgentCodingTool::NativeVibeWorker.allocate.send(:root_relative_patch, raw.b, "alpha")
    assert_includes patch, "diff --git a/file.txt b/file.txt\n"
    assert_includes patch, "--- a/file.txt\n+++ b/file.txt\n"
    assert_includes patch, "--- a/base/alpha/literal\n+after\n"
  end

  # Negative public journeys exercise actual strict export and path checks.
  def test_bad_export_and_scope_changes_never_yield_accepted_candidate
    %i[bad_export read_only_change new_path unexpected_limit unapproved_execution].each do |mode|
      fixture do
        code, _out, err = cli(*configure_policy(mode: mode))
        assert_equal 2, code, err
        report = handoff
        assert_equal "invalid_final", report.fetch("status")
        if mode == :unapproved_execution
          assert_includes report.dig("vibe_result", "errors").join, "unapproved tool in final output"
          refute report.fetch("final_valid")
        end
        assert_equal 1, report.dig("vibe_result", "inference_attempts")
        assert_equal({}, report.fetch("vibe_candidates"))
        assert_empty Dir.glob("#{@data}-runs/T/*/*.patch")
      end
    end
  end
end
