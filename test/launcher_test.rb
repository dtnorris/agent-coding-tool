# frozen_string_literal: true

require_relative "test_helper"
require "stringio"
require "rbconfig"
require "timeout"
require_relative "launcher_support"

# Exercises launcher lifecycle, authority and genuine child statuses in private fixtures.
class LauncherTest < Minitest::Test
  include TestHelpers
  include LauncherSupport

  def report
    JSON.parse(File.read(Dir.glob("#{@data}-runs/T/*/handoff.json").last))
  end

  def git(*args, chdir: nil)
    stdout, stderr, status = Open3.capture3("git", *args, **(chdir ? { chdir: chdir } : {}))
    assert status.success?, stderr
    stdout.strip
  end

  def assert_preflight_failure(pattern)
    old_pid = File.exist?(File.join(@root, "worker-pid")) ? File.read(File.join(@root, "worker-pid")) : nil
    error = assert_raises(AgentCodingTool::Error) { launcher.launch("T") }
    assert_match pattern, error.message
    refute @store.load("T")["started_at"]
    current_pid = File.exist?(File.join(@root, "worker-pid")) ? File.read(File.join(@root, "worker-pid")) : nil
    old_pid ? assert_equal(old_pid, current_pid) : assert_nil(current_pid)
  end

  # A reviewed fake worker loads this checkout through child_bootstrap. Inspect
  # its permit handoff and real preload startup without a broker/socket. Codex
  # continues to receive only its runtime allowlist, including after ENV drift.
  def test_fake_worker_preload_receives_frozen_same_source_bootstrap
    original = ENV.to_h
    begin
      ENV["ACT_IMPLEMENTATION"] = "invalid"
      ENV["ACT_COMPONENT_ROOT"] = "/changed-after-startup"
      ENV["ACT_RESOLVED_COMPOSITION"] = "invalid"
      ENV["UNRELATED_SECRET"] = "never-forward"
      worker = AgentCodingTool::Launcher.allocate.send(:worker_env)
      assert_equal %w[HOME PATH TMPDIR CODEX_HOME LANG LC_ALL].to_h { |key| [key, ENV[key]] }.compact, worker
      @fake = fake_executable
      @memory_broker = Struct.new(:endpoint).new({})
      captured = nil
      inspect = lambda do |name, **envelope|
        assert_equal "launcher_worker", name
        captured = envelope
        throw :inspected
      end
      catch(:inspected) do
        ChildProcesses.stub(:permit, inspect) do
          spawn_fake_worker(worker, File.realpath(@fake), "exec", unsetenv_others: true, pgroup: true)
        end
      end
      expected = worker.merge(AgentCodingTool::Bootstrap::CHILD_ENVIRONMENT)
      expected["ACT_COVERAGE_CONTEXT"] = ENV["ACT_COVERAGE_CONTEXT"] if ENV["ACT_COVERAGE_CONTEXT"]
      expected["ACT_TEST_CODING_SKILL"] = ENV["ACT_TEST_CODING_SKILL"]
      assert_equal expected, captured.fetch(:environment)
      assert_equal @memory_broker.endpoint, captured.fetch(:endpoint)
      assert_equal({ unsetenv_others: true, pgroup: true }, captured.fetch(:options))
      assert_equal ["exec"], captured.fetch(:arguments)
      # --version needs no Git request, so the real cold preload can initialize
      # its client capability without connecting to a broker. Keep real pipes,
      # unsetenv_others, child status and a finite owned cleanup deadline.
      Dir.mktmpdir("act-worker-bootstrap-") do |directory|
        File.open(File.join(directory, "stdout"), "w+") do |output|
          File.open(File.join(directory, "stderr"), "w+") do |error|
            pid = nil
            begin
              pid = spawn_fake_worker(worker, File.realpath(@fake), "--version",
                unsetenv_others: true, pgroup: true, out: output, err: error)
              _pid, status = Timeout.timeout(5) { Process.wait2(pid) }
              pid = nil
              output.rewind
              error.rewind
              assert status.success?, error.read
              assert_equal "codex-cli 0.162.1\n", output.read
            ensure
              if pid
                Process.kill("KILL", -pid) rescue Errno::ESRCH
                Process.waitpid(pid) rescue Errno::ECHILD
              end
            end
          end
        end
      end
    ensure
      ENV.replace(original)
      @memory_broker = nil
    end
  end

  # Verifies launch binds pushed base independent of dirty divergent ordinary checkout; assertion failures raise.
  def test_launch_binds_pushed_base_independent_of_dirty_divergent_ordinary_checkout
    fixture(git: true, process: true) do
      File.write(File.join(@ordinary, "file.txt"), "local\n")
      git("add", "-A", chdir: @ordinary)
      git("commit", "-m", "local divergent", chdir: @ordinary)
      File.write(File.join(@ordinary, "untracked"), "untouched")
      before = git("status", "--porcelain", "--untracked-files=all", chdir: @ordinary)
      assert_equal 0, launcher.launch("T", model: "explicit-model", reasoning: "high")
      state = @store.load("T")
      assert state["started_at"]
      refute state["result"]
      evidence = report
      worker = JSON.parse(File.read(File.join(@root, 'worker-process')))
      assert_equal evidence.fetch('child_pid'), worker.fetch('pid')
      assert_equal Process.pid, worker.fetch('parent')
      assert_equal worker.fetch('pid'), worker.fetch('group')
      assert_equal evidence.fetch('workspace'), worker.fetch('cwd')
      assert_equal @base, git("rev-parse", "HEAD", chdir: evidence.fetch("workspace"))
      assert_equal @remote, git("remote", "get-url", "origin", chdir: evidence.fetch("workspace"))
      assert_equal before, git("status", "--porcelain", "--untracked-files=all", chdir: @ordinary)
      prompt = File.binread(state.fetch("prompt_path"))
      consumed = File.binread(File.join(@root, "stdin"))
      assert consumed.start_with?(prompt + "\n\n--- ACT LOCAL CLI EXECUTION ENVELOPE ---")
      assert_includes consumed, "Worker-only tools, including connected GitHub integration, are unverified before startup"
      assert_includes consumed, "not a CLI refresh"
      assert_includes consumed, "--repository repo"
      assert_includes consumed, "candidate and companion apply/package JSON"
      assert_includes consumed, "Managers first use scoped discover/refresh"
      assert_includes @out.string, "progress"
      assert_includes @err.string, "stderr progress"
      assert_equal "Final worker response", File.read(evidence.fetch("final_path"))
      assert_equal "fixture-session", evidence.fetch("session_id")
      assert_nil evidence.fetch("session_transcript_path")
      assert_equal "exited", evidence.fetch("status")
      assert_equal 0, evidence.fetch("exit_status")
      assert evidence.fetch("final_valid")
      assert_equal @base, evidence.fetch("launch_heads").fetch("repo").fetch("pushed_sha")
      assert_equal @remote, evidence.fetch("writable_authority").fetch("remote_url")
      assert_equal 5, evidence.fetch("artifacts").length
      evidence.fetch("artifacts").each do |artifact|
        assert_equal Digest::SHA256.file(artifact.fetch("path")).hexdigest, artifact.fetch("sha256")
      end
      args = JSON.parse(File.read(File.join(@root, "argv")))
      assert_equal ['exec', '--ignore-user-config', '--ignore-rules', '--sandbox', 'workspace-write'], args.first(5)
      %w[approval_policy=never forced_login_method="chatgpt" model_provider="openai" sandbox_workspace_write.network_access=false features.multi_agent=false].each { |arg| assert_includes args, arg }
      assert_equal '-', args.last
      assert_includes args, 'model_reasoning_effort=high'
      refute JSON.parse(File.read(File.join(@root, 'envkeys'))).include?('OPENAI_API_KEY')
      assert_equal "IN_FLIGHT", @coordinator.status("T").fetch("status")
      assert_raises(AgentCodingTool::InvalidState) { launcher.launch("T") }
    end
  end

  # Verifies prepared prompt is consumed without reprepare and recommendation is advisory; assertion failures raise.
  def test_prepared_prompt_is_consumed_without_reprepare_and_recommendation_is_advisory
    fixture do
      # Exercise the actual runner/native-transport/fixture composition before
      # the launch journey. Only empty defaults are equivalent at this seam.
      workspace = File.join(@root, 'worktrees', 'T', 'repo')
      transport = AgentCodingTool::NativeCommandTransport.new
      response = transport.call(%w[git rev-parse HEAD], cwd: workspace)
      assert_equal [@base, '', 0, nil, true],
        [response.stdout, response.stderr, response.exitstatus, response.termsig, response.success?]
      assert_equal [@base, '', true], AgentCodingTool::CommandRunner.new.capture('git', 'rev-parse', 'HEAD', chdir: workspace)
      assert_equal @base, unit_capture('git', 'rev-parse', 'HEAD', chdir: workspace).first
      [
        { cwd: workspace, input: 'unexpected' },
        { cwd: workspace, env: { 'GIT_DIR' => '/foreign' } },
        { cwd: workspace, unsetenv_others: true },
        { cwd: workspace, binmode: true },
        { cwd: @ordinary }
      ].each do |fields|
        assert_raises(GitContract::UnexpectedObservation) { transport.call(%w[git rev-parse HEAD], **fields) }
      end
      assert_raises(GitContract::UnexpectedObservation) { transport.call(%w[git status], cwd: workspace) }
      assert_raises(GitContract::UnexpectedObservation) do
        transport.call(%w[git rev-parse --path-format=absolute --git-common-dir], cwd: @ordinary, binmode: true)
      end
      # A changed Git envelope must not weaken the separate preflight allowlist.
      assert_raises(GitContract::UnexpectedObservation) do
        unit_capture({ 'OPENAI_API_KEY' => 'forbidden' }, File.realpath(@fake), '--version', unsetenv_others: true)
      end
      assert_raises(GitContract::UnexpectedObservation) { unit_capture({}, File.realpath(@fake), '--version') }
      assert_equal [0, nil, true], [status_result(true).exitstatus, status_result(true).termsig, status_result(true).success?]
      assert_equal [1, nil, false], [status_result(false).exitstatus, status_result(false).termsig, status_result(false).success?]
      task_path = File.join(@data, "tasks", "T.yml")
      task = YAML.safe_load_file(task_path)
      task['worker_recommendation'] = { 'model' => 'Human UI Model', 'thinking' => 'ultra' }
      File.write(task_path, YAML.dump(task))
      prepared = @coordinator.prepare('T').fetch('state')
      prompt = File.binread(prepared.fetch('prompt_path'))
      assert_equal 1, prompt.scan(CodingSkillSupport::TEXT).length
      assert_equal AgentCodingTool::PromptRenderer::SKILL_IDENTITY, prepared.fetch('coding_skill')
      @coordinator.define_singleton_method(:prepare) { |*| raise 'unexpected reprepare' }
      assert_equal 0, launcher.launch('T')
      assert_equal prepared['prepared_at'], @store.load('T')['prepared_at']
      assert_equal prompt, File.binread(report.fetch('prompt_path'))
      assert File.binread(report.fetch('stdin_path')).start_with?(prompt + "\n\n--- ACT LOCAL CLI EXECUTION ENVELOPE ---")
      refute JSON.parse(File.read(File.join(@root, 'argv'))).include?('--model')
    end
  end

  # A missing skill during cold launch must not reserve work, create worktrees or
  # hand off a stale prompt. Inputs are isolated fixtures; unexpected errors fail.
  def test_unavailable_coding_skill_refuses_launch_before_reservation_or_handoff
    fixture do
      @coordinator.prepare('T')
      before = File.binread(@store.state_path('T'))
      @coordinator = AgentCodingTool::Coordinator.new(
        task_store: AgentCodingTool::TaskStore.new(File.join(@data, 'tasks')),
        state_store: @store, repo_inspector: @inspector,
        prompt_renderer: AgentCodingTool::PromptRenderer.new(skill_root: File.join(@root, 'missing-skill')),
        prompt_root: File.join(@data, 'state', 'prompts'))
      assert_preflight_failure(/coding skill: missing Git checkout/)
      assert_equal before, File.binread(@store.state_path('T'))
      refute File.exist?(File.join(@root, 'stdin'))
      assert_empty Dir.glob(File.join(@root, 'worktrees', '*'))
      assert_empty Dir.glob("#{@data}-runs/T/*/handoff.json")
    end
  end

  def test_dependency_blockers_and_previous_outcomes_do_not_get_erased
    fixture do
      write_task(@data, id: 'D', repositories: { 'repo' => { 'access' => 'read_only', 'path' => @ordinary } })
      task_path = File.join(@data, 'tasks', 'T.yml')
      task = YAML.safe_load_file(task_path)
      task['depends_on'] = ['D']
      File.write(task_path, YAML.dump(task))
      assert_preflight_failure(/dependencies incomplete/)
      @coordinator.record('D', outcome: 'complete')
      @coordinator.prepare('T')
      @coordinator.record('T', outcome: 'needs_judgment', summary: 'keep decision')
      before = File.binread(@store.state_path('T'))
      assert_preflight_failure(/recorded outcome/)
      assert_equal before, File.binread(@store.state_path('T'))
    end
  end

  def test_dependencies_are_rechecked_after_preparation
    fixture do
      write_task(@data, id: 'D', repositories: { 'repo' => { 'access' => 'read_only', 'path' => @ordinary } })
      @coordinator.record('D', outcome: 'complete')
      write_task(@data, id: 'T', depends_on: ['D'], repositories: { 'repo' => { 'access' => 'write', 'path' => @ordinary } })
      @coordinator.prepare('T')
      @coordinator.reset('D')
      assert_preflight_failure(/BLOCKED/)
    end
  end

  # Verifies stale input and changed remote authority fail closed; assertion failures raise.
  def test_stale_input_and_changed_remote_authority_fail_closed
    fixture(git: true, mutable_remote: true) do
      @coordinator.prepare('T')
      File.write(File.join(@ordinary, 'file.txt'), "new\n")
      git("add", "-A", chdir: @ordinary)
      git("commit", "-m", 'new', chdir: @ordinary)
      git('push', 'origin', 'HEAD:refs/heads/main', chdir: @ordinary)
      assert_preflight_failure(/STALE/)
    end
    fixture(git: true) do
      @coordinator.prepare('T')
      second = File.join(@root, 'second.git')
      @memory_world.remote(url: second, from: @memory_checkout)
      FileUtils.mkdir_p(second)
      git('remote', 'set-url', 'origin', second, chdir: @ordinary)
      assert_preflight_failure(/authority changed/)
    end
  end

  # Public diagnostics preserve supported options and refuse before reservation
  # or worker handoff. External boundaries use the existing finite fixture.
  def test_collision_is_not_implicitly_overridden
    [false, true].each do |multiple|
      fixture do
        names = multiple ? %w[zeta af-workloads] : %w[af-workloads]
        others = multiple ? %w[MDL-02 MDL-01] : %w[MDL-01]
        names.each do |name|
          @inspector.heads[name] = @base
          @inspector.remote_urls[name] = File.join(@root, "#{name}.git")
          FileUtils.mkdir_p(@inspector.remote_urls.fetch(name))
        end
        repositories = names.to_h { |name| [name, { 'access' => 'write', 'path' => @ordinary }] }
        write_task(@data, id: 'FO-30', repositories: repositories)
        others.each do |id|
          write_task(@data, id: id, repositories: repositories)
          @coordinator.prepare(id)
          @coordinator.start(id)
        end
        prepared = @coordinator.prepare('FO-30')
        assert_equal others.sort, prepared.fetch('write_collisions').map { |row| row.fetch('task_id') }.sort
        before = File.binread(File.join(@data, 'state', 'FO-30.yml'))
        cli = AgentCodingTool::CLI.new(root: Dir.pwd, data_root: @data, out: @out, err: @err)
        worker = launcher
        AgentCodingTool::Launcher.stub(:new, worker) do
          [[], %w[--reasoning high], %w[--model gpt-6.1-sol], %w[--model gpt-6.1-sol --reasoning high]].each do |options|
            @err.truncate(0)
            @err.rewind
            assert_equal 2, cli.run(['launch', 'FO-30', '--codex', *options])
            retry_argv = ['act', 'launch', 'FO-30', '--codex', *options, '--allow-write-collision']
            assert_equal <<~MESSAGE, @err.string
              ERROR: FO-30 was not started: another task has overlapping write scope.
                • Repository/s: #{names.sort.join(', ')}
                • Other task/s: #{others.sort.join(', ')}
              Next steps:
                • If you have reviewed the overlap and explicitly authorize parallel
                  development, retry with:
                • #{Shellwords.join(retry_argv)}
            MESSAGE
            assert_equal retry_argv, Shellwords.split(@err.string.lines.last.strip.delete_prefix('• '))
            assert_equal before, File.binread(File.join(@data, 'state', 'FO-30.yml'))
            refute File.exist?(File.join(@root, 'worker-pid'))
            refute File.exist?(File.join(@root, 'argv'))
            refute File.exist?(File.join("#{@data}-runs", 'FO-30'))
          end
          @err.truncate(0)
          @err.rewind
          assert_equal 2, cli.run(['launch', 'FO-30', '--codex', '--model', 'model;unsafe'])
          assert_equal "ERROR: launch: invalid explicit model\n", @err.string
        end
        refute @store.load('FO-30')['write_collision_override']
      end
    end
  end

  # The public Vibe flag authorizes manual overlap for this attempt only.
  # All reservation checks and durable evidence are real; no Vibe process runs.
  def test_vibe_explicit_collision_override_records_manual_reservation
    require_relative "../lib/agent_coding_tool/native_vibe_worker"
    fixture do
      write_task(@data, id: "OTHER", repositories: { "repo" => { "access" => "write", "path" => @ordinary } })
      @coordinator.prepare("OTHER")
      @coordinator.start("OTHER")
      @inspector.heads["repo"] = @base = "b" * 40
      assert_equal "STALE", @coordinator.status("OTHER").fetch("status")
      @coordinator.prepare("T")
      other_path = File.join(@data, "state", "OTHER.yml")
      other_before = File.binread(other_path)
      before = @store.load("T")
      adapter = Struct.new(:policy_digest, :authorization_digest, :evidence_dir).new("policy", "authorization")
      adapter.define_singleton_method(:prepare!) do |report:, prompt:, fixture:, on_spawn:|
        self.evidence_dir = File.join(fixture, "vibe")
        Dir.mkdir(evidence_dir)
        File.binwrite(File.join(evidence_dir, "prompt.txt"), prompt)
        ["synthetic-vibe"]
      end
      instance = launcher
      store = @store
      attempts = 0
      instance.define_singleton_method(:execute_vibe) do |_run_dir, _manager|
        raise "worker handed off before reservation" unless store.load("T")["started_at"]
        attempts += 1
        @report.merge!("status" => "exited", "exit_status" => 0)
        save_report
        0
      end
      cli = AgentCodingTool::CLI.new(root: Dir.pwd, data_root: @data, out: @out, err: @err)
      cli.instance_variable_set(:@coordinator, @coordinator)
      AgentCodingTool::NativeVibeWorker.stub(:new, adapter) do
        AgentCodingTool::Launcher.stub(:new, instance) do
          assert_equal 2, cli.run(%w[launch T --vibe])
          assert_includes @err.string, "act launch T --vibe --allow-write-collision"
          assert_equal before, @store.load("T")
          refute adapter.evidence_dir
          refute File.exist?(File.join("#{@data}-runs", "T"))
          assert_equal 0, attempts

          assert_equal 0, cli.run(%w[launch T --vibe --allow-write-collision]), @err.string
        end
      end
      assert_equal 1, attempts
      authorization = report.fetch("collision_authorization")
      assert_equal "explicit_permission", authorization.fetch("admission_basis")
      assert_equal ["OTHER"], authorization.fetch("unverified_manual_conflicts").map { |row| row.fetch("task_id") }
      assert_equal "STALE", authorization.fetch("unverified_manual_conflicts").first.fetch("status")
      assert_equal authorization, @store.load("T").dig("write_collision_override", "launch")
      assert_equal "operator_authorized_manual_overlap", @store.load("T").dig("write_overlap", "basis")
      assert_equal other_before, File.binread(other_path)
      assert_equal "vibe", report.fetch("worker")
      refute @store.load("T")["result"]
      assert_empty Dir.glob("#{@data}-runs/T/*/delivery.json")
      assert_includes @err.string, "external worker isolation and activity are unverified"
    end
  end

  def test_stale_manual_in_flight_reservation_requires_judgment
    fixture do
      write_task(@data, id: 'OTHER', repositories: { 'alias' => { 'access' => 'write', 'path' => @ordinary } })
      @coordinator.prepare('OTHER')
      @coordinator.start('OTHER')
      File.write(File.join(@ordinary, 'file.txt'), 'pushed movement')
      @inspector.heads['repo'] = 'b' * 40
      assert_equal 'STALE', @coordinator.status('OTHER')['status']
      assert_preflight_failure(/unresolved in-flight reservation/)
      assert @store.load('OTHER')['started_at']
    end
  end

  def test_missing_binary_auth_and_unsupported_help_fail_without_preparation
    fixture do
      File.unlink(@fake)
      assert_preflight_failure(/CLI missing/)
      assert_empty @store.load('T')
    end
    ['', 'Logged in using an API key', 'unknown authentication'].each do |auth|
      fixture do
        write_fake(auth: auth)
        assert_preflight_failure(/ChatGPT account required/)
        assert_empty @store.load('T')
      end
    end
    fixture do
      write_fake(help: false)
      assert_preflight_failure(/safe exec flags/)
    end
  end

  def test_unsupported_sandbox_version_and_legacy_help_refuse_worker_launch
    fixture do
      write_fake(version: 'codex-cli 0.163.0')
      assert_preflight_failure(/unsupported Codex sandbox version/)
      assert_empty @store.load('T')
    end
    fixture do
      write_fake(sandbox_help: 'Usage: codex sandbox macos --full-auto [COMMAND]...')
      error = assert_raises(AgentCodingTool::InvalidState) { launcher(real_sandbox_probe: true).launch('T') }
      assert_match(/lacks flat sandbox probe/, error.message)
      refute @store.load('T')['started_at']
      assert_equal 'preflight_failed', report.fetch('status')
    end
  end

  def test_zero_writers_malformed_task_and_unsupported_branch
    [ {}, { 'repo' => { 'access' => 'read_only', 'path' => nil } } ].each do |repos|
      fixture do
        write_task(@data, id: 'T', repositories: repos)
        assert_preflight_failure(/non-empty mapping|read-only launch requires an existing valid checkpoint exemption/)
      end
    end
    fixture do
      File.write(File.join(@data, 'tasks', 'T.yml'), "--- [unterminated")
      assert_preflight_failure(/malformed/)
    end
    fixture do
      @coordinator.prepare('T')
      state = @store.load('T')
      state['snapshot']['repo']['branch'] = 'release'
      @store.write('T', state)
      assert_preflight_failure(/unsupported branch/)
    end
  end

  def test_prompt_tampering_and_missing_freshness
    fixture do
      @coordinator.prepare('T')
      File.write(@store.load('T')['prompt_path'], 'tampered')
      assert_preflight_failure(/prompt changed/)
    end
    fixture do
      @coordinator.prepare('T')
      FileUtils.mv(@remote, "#{@remote}-offline")
      assert_preflight_failure(/cannot resolve pushed/)
    end
  end

  def test_foreign_dirty_partial_or_symlinked_evidence_is_never_repaired
    fixture do
      target = "#{@data}-runs/T/foreign/checkout"
      FileUtils.mkdir_p(target)
      File.chmod(0o700, "#{@data}-runs")
      File.write(File.join(target, 'untracked'), 'keep')
      assert_preflight_failure(/partial\/foreign/)
      assert_equal 'keep', File.read(File.join(target, 'untracked'))
    end
    fixture do
      File.symlink(@ordinary, "#{@data}-runs")
      assert_preflight_failure(/symlinked evidence/)
      assert File.symlink?("#{@data}-runs")
    end
  end

  def test_private_checkpoint_evidence_coexists_with_worker_reports
    fixture do
      checkpoint = File.join("#{@data}-runs", "checkpoints", "NC-02D", "attempt")
      FileUtils.mkdir_p(checkpoint, mode: 0o700)
      File.write(File.join(checkpoint, "current.json"), '{"preserved":true}')
      before = File.binread(File.join(checkpoint, "current.json"))
      audit = File.join("#{@data}-runs", AgentCodingTool::LifecycleOverride::NAMESPACE, "T", "declaration")
      FileUtils.mkdir_p(audit, mode: 0o700)
      File.binwrite(File.join(audit, "original.yml"), "raw\xff".b)
      other_run = File.join("#{@data}-runs", "OTHER", "earlier")
      FileUtils.mkdir_p(other_run)
      File.write(File.join(other_run, "handoff.json"), JSON.generate(
        "schema_version" => AgentCodingTool::Launcher::SCHEMA, "task_id" => "OTHER",
        "preparation" => {}, "status" => "exited"
      ))

      assert_equal 0, launcher.launch("T")
      assert_equal "exited", report.fetch("status")
      assert_equal before, File.binread(File.join(checkpoint, "current.json"))
      assert_equal "raw\xff".b, File.binread(File.join(audit, "original.yml"))
    end
  end

  def test_regular_finder_metadata_coexists_with_valid_worker_evidence
    fixture do
      root = "#{@data}-runs"
      FileUtils.mkdir_p(root, mode: 0o700)
      finder = File.join(root, ".DS_Store")
      bytes = "\x00Finder\xffmetadata".b
      File.binwrite(finder, bytes)
      other = File.join(root, "OTHER", "earlier", "handoff.json")
      FileUtils.mkdir_p(File.dirname(other))
      File.write(other, JSON.generate(
        "schema_version" => AgentCodingTool::Launcher::SCHEMA, "task_id" => "OTHER",
        "preparation" => {}, "status" => "exited"
      ))
      [File.dirname(File.dirname(other)), File.dirname(other), File.join(root, "T")].each do |directory|
        FileUtils.mkdir_p(directory)
        File.binwrite(File.join(directory, ".DS_Store"), bytes)
      end

      assert_equal 0, launcher.launch("T")
      assert_equal "exited", report.fetch("status")
      assert_equal 1, report.fetch("attempt")
      assert_equal bytes, File.binread(finder)
      assert File.file?(other)
    end
  end

  def test_finder_metadata_does_not_hide_unknown_worker_liveness
    fixture do
      root = "#{@data}-runs"
      FileUtils.mkdir_p(root, mode: 0o700)
      finder = File.join(root, ".DS_Store")
      File.binwrite(finder, "Finder bytes\x00".b)
      other = File.join(root, "OTHER", "earlier", "handoff.json")
      FileUtils.mkdir_p(File.dirname(other))
      File.write(other, JSON.generate(
        "schema_version" => AgentCodingTool::Launcher::SCHEMA, "task_id" => "OTHER",
        "preparation" => { "repo" => { "remote_url" => @remote, "branch" => "main", "pushed_sha" => @base } },
        "writable_repository" => "repo", "status" => "running"
      ))

      assert_preflight_failure(/unknown execution evidence/)
      cli = AgentCodingTool::CLI.new(root: Dir.pwd, data_root: @data, out: @out, err: @err)
      worker = launcher
      AgentCodingTool::Launcher.stub(:new, worker) do
        assert_equal 2, cli.run(%w[launch T --codex --allow-write-collision --allow-write-collision])
      end
      assert_includes @err.string, 'unknown execution evidence'
      refute_includes @err.string, 'Next steps:'
      refute @store.load('T')['started_at']
      assert_equal "Finder bytes\x00".b, File.binread(finder)
    end
  end

  def test_only_regular_finder_metadata_is_ignored
    [:symlink, :directory, :foreign_file, :nested_symlink, :nested_directory, :nested_fifo].each do |kind|
      fixture do
        root = "#{@data}-runs"
        FileUtils.mkdir_p(root, mode: 0o700)
        case kind
        when :symlink then File.symlink(@ordinary, File.join(root, ".DS_Store"))
        when :directory then Dir.mkdir(File.join(root, ".DS_Store"))
        when :foreign_file then File.write(File.join(root, ".other"), "foreign")
        when :nested_symlink, :nested_directory, :nested_fifo
          task_root = File.join(root, "OTHER")
          Dir.mkdir(task_root)
          path = File.join(task_root, ".DS_Store")
          File.symlink(File.join(root, "absent"), path) if kind == :nested_symlink
          Dir.mkdir(path) if kind == :nested_directory
          File.mkfifo(path) if kind == :nested_fifo
        end
        assert_preflight_failure(kind.to_s.start_with?("nested_") ? /partial\/foreign run artifacts/ : /foreign evidence entry/)
      end
    end
  end

  def test_replaced_or_nonprivate_checkpoint_namespace_fails_closed
    %w[checkpoints .lifecycle-overrides].product([:symlink, :file, :nonprivate]).each do |namespace, replacement|
      fixture do
        root = "#{@data}-runs"
        FileUtils.mkdir_p(root, mode: 0o700)
        checkpoint = File.join(root, namespace)
        case replacement
        when :symlink then File.symlink(@ordinary, checkpoint)
        when :file then File.write(checkpoint, "foreign")
        when :nonprivate
          Dir.mkdir(checkpoint, 0o700)
          File.chmod(0o755, checkpoint)
        end
        assert_preflight_failure(/foreign (?:checkpoint|lifecycle override) evidence/)
      end
    end
  end

  def test_unexpected_directory_and_malformed_worker_report_still_fail_closed
    fixture do
      root = "#{@data}-runs"
      FileUtils.mkdir_p(File.join(root, "unexpected", "attempt"))
      File.chmod(0o700, root)
      assert_preflight_failure(/partial\/foreign run artifacts/)
    end
    fixture do
      path = File.join("#{@data}-runs", "OTHER", "attempt", "handoff.json")
      FileUtils.mkdir_p(File.dirname(path))
      File.chmod(0o700, "#{@data}-runs")
      File.write(path, '{"schema_version":"foreign"}')
      assert_preflight_failure(/unknown\/malformed evidence schema/)
    end
  end

  def test_process_failure_and_invalid_final_preserve_real_exit_and_reservation
    %w[failure missing invalid].each do |mode|
      fixture(process: true) do
        write_fake(mode)
        assert_equal(mode == 'failure' ? 7 : 0, launcher.launch('T'))
        assert @store.load('T')['started_at']
        refute @store.load('T')['result']
        assert_equal(mode == 'failure' ? 'exited' : 'invalid_final', report['status'])
        assert File.file?(report['jsonl_path'])
        assert_includes @err.string, 'missing/invalid final' unless mode == 'failure'
      end
    end
  end

  def test_child_start_failure_retains_recoverable_evidence
    fixture(process: true) do
      failing_spawn = ->(*) { raise Errno::ENOENT, 'simulated child start failure' }
      assert_equal 127, launcher(spawner: failing_spawn).launch('T')
      assert_equal 'child_start_failed', report['status']
      assert @store.load('T')['started_at']
      refute @store.load('T')['result']
      assert File.file?(report['stdin_path'])
      refute File.exist?(File.join(@root, 'worker-pid'))
    end
  end

  def test_ctrl_c_targets_child_group_preserves_status_and_does_not_orphan
    fixture(process: true) do
      write_fake('sleep')
      sender = Thread.new do
        Timeout.timeout(5) { sleep 0.01 until File.exist?(File.join(@root, 'stdin')) }
        Process.kill('INT', Process.pid)
      end
      assert_equal 130, launcher.launch('T')
      sender.value
      assert_equal 'INT', File.read(File.join(@root, 'interrupted'))
      assert_equal 'interrupted', report['status']
      assert_raises(Errno::ESRCH) { Process.kill(0, report['child_pid']) }
      assert @store.load('T')['started_at']
    end
    # A fresh, non-cooperating child acknowledges INT but cannot finish itself
    # before the production three-second shutdown deadline. Timeout is only the
    # outer failure bound; Launcher owns group termination and genuine reaping.
    fixture(process: true) do
      write_fake('ignore-int')
      interrupted_at = nil
      sender = Thread.new do
        Timeout.timeout(5) { sleep 0.01 until File.file?(File.join(@root, 'worker-ready')) }
        interrupted_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        Process.kill('INT', Process.pid)
      end
      begin
        assert_equal 137, Timeout.timeout(7) { launcher.launch('T') }
        sender.value
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - interrupted_at
        assert_operator elapsed, :>=, 3
        assert_operator elapsed, :<, 6
        assert_equal 'INT', File.read(File.join(@root, 'interrupted'))
        assert_equal 9, report.fetch('signal')
        assert_equal 137, report.fetch('exit_status')
        assert_equal 'interrupted', report.fetch('status')
        assert_raises(Errno::ESRCH) { Process.kill(0, report.fetch('child_pid')) }
        assert @store.load('T')['started_at']
      ensure
        sender.kill if sender.alive?
        sender.join
      end
    end
  end

  def test_simulated_host_crash_blocks_relaunch_even_after_manual_prepare_erases_marker
    fixture(process: true) do
      assert_equal 0, launcher.launch('T')
      path = Dir.glob("#{@data}-runs/T/*/handoff.json").last
      evidence = JSON.parse(File.read(path))
      evidence['status'] = 'running'
      evidence['child_pid'] = 99999999
      File.write(path, JSON.generate(evidence))
      state_before = @store.load('T')
      assert_raises(AgentCodingTool::InvalidState) { @coordinator.prepare('T') }
      assert_equal state_before, @store.load('T')
      before = File.binread(path)
      assert_raises(AgentCodingTool::InvalidState) { launcher.launch('T') }
      assert_equal state_before, @store.load('T')
      assert_equal before, File.binread(path)
    end
  end

  def test_cli_requires_opt_in_and_rejects_provider_sandbox_and_collision_overrides
    fixture do
      cli = AgentCodingTool::CLI.new(root: Dir.pwd, data_root: @data, out: @out, err: @err)
      [%w[launch T], %w[launch T --other], %w[launch T --codex --sandbox danger-full-access],
       %w[launch T --codex --provider api]].each do |args|
        assert_equal 2, cli.run(args)
      end
      refute @store.load('T')['started_at']
      assert_raises(AgentCodingTool::InvalidTask) { launcher.launch('T', reasoning: 'ultra') }
      assert_raises(AgentCodingTool::InvalidTask) { launcher.launch('../T') }
    end
  end

  # Verifies exit provenance exposes midflight head movement without rewriting preparation; assertion failures raise.
  def test_exit_provenance_exposes_midflight_head_movement_without_rewriting_preparation
    fixture(process: true) do
      @coordinator.prepare('T')
      File.write(File.join(@ordinary, 'file.txt'), 'later pushed version')
      later = 'b' * 40
      spawning = lambda do |*args, **options|
        pid = spawn_fake_worker(*args, **options)
        @inspector.heads['repo'] = later
        pid
      end
      assert_equal 0, launcher(spawner: spawning).launch('T')
      evidence = report
      assert_equal @base, evidence['preparation']['repo']['pushed_sha']
      assert_equal @base, evidence['launch_heads']['repo']['pushed_sha']
      assert_equal later, evidence['exit_heads']['repo']['pushed_sha']
      assert_equal 'stale', evidence['writable_freshness']
      assert_includes @err.string, 'STALE INPUT'
      assert_equal 'STALE', @coordinator.status('T')['status']
      refute @store.load('T')['result']
    end
  end

  # Verifies exit freshness unavailable is reported without losing worker status; assertion failures raise.
  def test_exit_freshness_unavailable_is_reported_without_losing_worker_status
    fixture(process: true) do
      spawning = lambda do |*args, **options|
        pid = spawn_fake_worker(*args, **options)
        FileUtils.mv(@remote, "#{@remote}-offline")
        pid
      end
      assert_equal 0, launcher(spawner: spawning).launch('T')
      assert_match(/cannot resolve pushed/, report.fetch('exit_freshness_error'))
      refute report.key?('exit_heads')
      assert @store.load('T')['started_at']
    end
  end

  def test_read_only_movement_preserves_original_snapshot_and_discloses_refreshed_heads
    fixture(process: true) do
      reader = File.join(@root, 'reader.git')
      reader_checkout = File.join(@root, 'reader')
      FileUtils.mkdir_p([reader, reader_checkout])
      @inspector.heads['reader'] = @base
      @inspector.remote_urls['reader'] = reader
      write_task(@data, id: 'T', repositories: {
        'repo' => { 'access' => 'write', 'path' => @ordinary },
        'reader' => { 'access' => 'read_only', 'path' => reader_checkout }
      })
      @coordinator.prepare('T')
      File.write(File.join(@ordinary, 'file.txt'), 'reader later')
      later = @inspector.heads['reader'] = 'b' * 40
      assert_equal 0, launcher.launch('T')
      assert_equal @base, report['preparation']['reader']['pushed_sha']
      assert_equal later, report['launch_heads']['reader']['pushed_sha']
      assert_includes File.read(report['stdin_path']), later
      assert_equal 'IN_FLIGHT', @coordinator.status('T')['status']
    end
  end

  def test_start_gate_failure_never_delivers_prompt_or_starts_child
    fixture do
      @coordinator.define_singleton_method(:start) { |_id, **_options| raise AgentCodingTool::InvalidState, 'start gate rejected' }
      assert_preflight_failure(/start gate rejected/)
      assert_equal 'judgment_required', report['status']
      assert File.file?(report['stdin_path'])
      refute File.exist?(File.join(@root, 'stdin'))
    end
  end

  # Verifies incompatible snapshot and foreign project configuration block worker; assertion failures raise.
  def test_incompatible_snapshot_and_foreign_project_configuration_block_worker
    fixture do
      @coordinator.prepare('T')
      state = @store.load('T')
      state['snapshot']['repo'].delete('remote_url')
      @store.write('T', state)
      assert_preflight_failure(/missing repository identity/)
    end
    fixture(git: true, mutable_remote: true) do
      FileUtils.mkdir_p(File.join(@ordinary, '.codex'))
      File.write(File.join(@ordinary, '.codex', 'config.toml'), 'sandbox_mode="danger-full-access"')
      git('add', '--', '.codex', chdir: @ordinary)
      git('commit', '-m', 'unsafe config', chdir: @ordinary)
      git('push', 'origin', 'HEAD:refs/heads/main', chdir: @ordinary)
      assert_preflight_failure(/Codex configuration/)
      assert_equal 'preflight_failed', report['status']
    end
  end

  # Verifies cli returns real nonzero worker code using fake path; assertion failures raise.
  def test_cli_returns_real_nonzero_worker_code_using_fake_path
    fixture(git: true, process: true) do
      write_fake('failure')
      stdout, stderr, status = cold_launcher('launch', 'T', '--codex')
      assert_equal 7, status.exitstatus, stderr
      assert_includes stdout, 'progress'
      assert_includes stderr, 'Run evidence:'
      assert_equal 'exited', report['status']
      assert_equal "linux", report.fetch("sandbox_probe").fetch("platform") if RUBY_PLATFORM.include?("linux")
      refute @store.load('T')['result']
    end
  end

  def test_launch_fails_before_reservation_if_sandbox_can_write_private_evidence
    fixture do
      write_fake('leaky')
      error = assert_raises(AgentCodingTool::InvalidState) { launcher(real_sandbox_probe: true).launch("T") }
      assert_includes error.message, "sandbox boundary unverified"
      refute @store.load("T")["started_at"]
      assert_nil report["sandbox_probe"]
      refute File.exist?(File.join(@root, "worker-pid"))
      assert_equal "preflight_failed", report.fetch("status")
    end
  end

  def test_sandbox_probe_uses_private_config_home_and_supported_root_flags
    fixture do
      operator_home = File.join(@root, 'operator-codex')
      FileUtils.mkdir_p(operator_home)
      File.write(File.join(operator_home, 'config.toml'), 'sandbox_mode="danger-full-access"')
      prior_home = ENV['CODEX_HOME']
      ENV['CODEX_HOME'] = operator_home
      begin
        assert_equal 0, launcher(real_sandbox_probe: true).launch('T')
        refute_equal operator_home, @observed_sandbox_home
        refute File.exist?(@observed_sandbox_home)
        assert_equal 'exited', report.fetch('status')
      ensure
        ENV['CODEX_HOME'] = prior_home
      end
    end
  end

  def test_launch_handoff_pins_read_only_dependency_and_probes_its_boundary
    fixture do
      @dep_ordinary = File.join(@root, "reader")
      dep_remote = File.join(@root, "dep.git")
      FileUtils.mkdir_p([@dep_ordinary, dep_remote])
      File.write(File.join(@dep_ordinary, "file.txt"), "dependency")
      dep_base = "b" * 40
      @inspector.heads["dep"] = dep_base
      @inspector.remote_urls["dep"] = dep_remote
      task_path = File.join(@data, "tasks", "T.yml")
      task = YAML.safe_load_file(task_path)
      task["repositories"]["dep"] = { "access" => "read_only", "path" => @dep_ordinary }
      File.write(task_path, YAML.dump(task))
      assert_equal 0, launcher(real_sandbox_probe: true).launch("T")
      dependency = report.fetch("worktrees").fetch("entries").find { |entry| entry["name"] == "dep" }
      assert_equal dep_base, dependency.fetch("base_sha")
      assert_equal dep_base, report.fetch("preparation").fetch("dep").fetch("pushed_sha")
      assert_nil dependency.fetch("branch")
      assert_equal dep_remote, dependency.fetch("remote_url")
      assert_equal File.join(@root, "worktrees", "T", "dep"), dependency.fetch("path")
      assert_includes File.binread(report.fetch("stdin_path")), dependency.fetch("path")
      assert_equal 8, report.fetch("sandbox_probe").fetch("protected_paths")
      assert_equal "exited", report.fetch("status")
    end
  end

  # Verifies two writable worktrees keep separate prepared authorities; assertion failures raise.
  def test_two_writable_worktrees_keep_separate_prepared_authorities
    fixture(git: true) do
      other = File.join(@root, "other")
      remote = File.join(@root, "other.git")
      memory_repository(@memory_world, path: other, remote: remote)
      task_path = File.join(@data, "tasks", "T.yml")
      task = YAML.safe_load_file(task_path)
      task.fetch("repositories")["other"] = { "access" => "write", "path" => other }
      File.write(task_path, YAML.dump(task))
      assert_equal 0, launcher(real_sandbox_probe: true).launch("T")
      handoff = report
      entries = handoff.fetch("worktrees").fetch("entries")
      assert_equal %w[other repo], entries.select { |item| item["access"] == "write" }.map { |item| item["name"] }.sort
      assert_equal [@remote, remote].sort, entries.map { |item| item.fetch("remote_url") }.sort
      assert_equal [@base, @base], entries.map { |item| item.fetch("base_sha") }
      secondary = File.join(@root, "worktrees", "T", "attempt-1", "other")
      command = JSON.parse(File.read(File.join(@root, "argv")))
      assert_includes command, "sandbox_workspace_write.writable_roots=#{JSON.generate([secondary, handoff.fetch('fixture').fetch('path')])}"
      assert_equal @base, git("rev-parse", "HEAD", chdir: secondary)
      assert_equal "act/T/attempt-1", git("branch", "--show-current", chdir: secondary)
      assert_equal remote, git("remote", "get-url", "origin", chdir: other)
    end
  end
  # External observations reserve whole repositories, have no managed parallel
  # exception, and cannot allocate a managed attempt before explicit closeout.
  def test_external_conflicts_refuse_launch_even_with_override_and_namespace_is_strict
    fixture do
      write_task(@data, id: "OTHER", repositories: { "repo" => { "access" => "write", "path" => @ordinary } })
      @coordinator.prepare("T")
      activity = @coordinator.external_activity
      document = activity.report("OTHER", reporter: "operator", kind: "fake", scope_complete: true)
      state = @store.load("T")
      [nil, Object.new].each do |vibe_worker|
        [false, true].each do |explicit|
          error = assert_raises(AgentCodingTool::InvalidState) do
            launcher.launch("T", allow_write_collision: explicit, vibe_worker: vibe_worker)
          end
          assert_includes error.message, "external activity conflict"
        end
      end
      assert_equal state, @store.load("T")
      refute File.exist?(File.join("#{@data}-runs", "T"))
      activity.end_activity("OTHER", document.fetch("active").fetch("observation_id"), disposition: "ended")
      assert_equal 0, launcher.launch("T")
      # Recognition is precise: adding a foreign entry still blocks reports.
      path = File.join("#{@data}-runs", AgentCodingTool::ExternalActivity::NAMESPACE, "foreign")
      File.write(path, "private sentinel")
      File.chmod(0o600, path)
      assert_raises(AgentCodingTool::InvalidState) { launcher.send(:reports) }
    end
  end

  # Models the real worker's lock release and a report before automatic delivery.
  # The shared delivery gate refuses before validating/publishing a fake result;
  # manual multi-delivery also enters that gate before creating candidate records.
  def test_external_report_after_worker_handoff_blocks_automatic_and_multi_delivery
    fixture do
      validation = "#{@data}-validation"
      FileUtils.mkdir_p(validation)
      File.write(File.join(validation, "T.yml"), "---\n")
      worker = launcher
      execute = worker.method(:execute)
      activity = @coordinator.external_activity
      worker.define_singleton_method(:execute) do |command, lock|
        result = execute.call(command, lock)
        lock.flock(File::LOCK_UN)
        activity.report("T", reporter: "operator", kind: "external-fake")
        result
      end
      assert_equal 2, worker.launch("T")
      assert_includes @err.string, "external activity conflict"
      assert_equal "exited", report.fetch("status")
      assert @store.load("T")["started_at"]
      refute @store.load("T")["result"]
      assert_empty Dir.glob("#{@data}-runs/T/*/delivery.json")
      run_dir = File.dirname(Dir.glob("#{@data}-runs/T/*/handoff.json").fetch(0))
      error = assert_raises(AgentCodingTool::InvalidState) do
        AgentCodingTool::MultiDeliveryManager.new(data_root: @data, coordinator: @coordinator)
          .deliver_multi_locked("T", run_dir, report)
      end
      assert_includes error.message, "external activity conflict"
      refute File.exist?(File.join(run_dir, "repositories"))
    end
  end
end
