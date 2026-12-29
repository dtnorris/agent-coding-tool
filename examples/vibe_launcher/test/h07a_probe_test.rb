#!/usr/bin/env ruby
# frozen_string_literal: true

require "minitest/autorun"
require "digest"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"
require_relative "../h07a_probe"
require_relative "../h07a_verify"

# Non-spawning H07A tests. Only temporary fixture files are created.
module H07ATestHelpers
  FakeStatus = Struct.new(:exitstatus, :termsig)

  def valid_authorization(root)
    executable_paths = {
      "git" => "/usr/bin/git", "ruby" => "/usr/bin/ruby", "ps" => "/bin/ps",
      "pgrep" => "/usr/bin/pgrep", "sysctl" => "/usr/sbin/sysctl"
    }
    files = H07A::REPOSITORY_FILES.to_h do |path|
      [path, { "sha256" => "1" * 64, "mode" => 0o600 }]
    end
    {
      "schema" => H07A::AUTHORIZATION_SCHEMA,
      "run_id" => "h07a-test-001",
      "repository" => {
        "path" => File.join(root, "repository"), "head" => "a" * 40,
        "remote_url" => "git@example.invalid:h07a/fixture.git",
        "index_sha256" => "2" * 64, "index_mode" => 0o600, "files" => files
      },
      "executables" => executable_paths.to_h do |name, path|
        [name, { "path" => path, "sha256" => Digest::SHA256.hexdigest(name) }]
      end,
      "harness" => {
        "probe_path" => File.join(root, "h07a_probe.rb"), "probe_sha256" => "3" * 64,
        "verifier_path" => File.join(root, "h07a_verify.rb"), "verifier_sha256" => "4" * 64,
        "prototype_path" => File.join(root, "prototype.rb"), "prototype_sha256" => "5" * 64
      },
      "limits" => {
        "command_seconds" => 10.0, "timeout_probe_seconds" => 1.0,
        "ready_seconds" => 2.0, "post_exit_grace_seconds" => 1.0,
        "wall_clock_seconds" => 60.0
      },
      "approval" => {
        "environment" => "test-host",
        "approved_argv" => [
          "/usr/bin/ruby", "${probe_path}", "--authorization", "${authorization_path}",
          "--authorization-sha256", "${authorization_sha256}", "--root", "${root}", "--execute"
        ],
        "approved_verifier_argv" => [
          "/usr/bin/ruby", "${verifier_path}", "--authorization", "${authorization_path}",
          "--authorization-sha256", "${authorization_sha256}", "--root", "${root}",
          "--report", "${output_path}", "--execute"
        ],
        "evidence" => ["independent-limit-record"],
        "physical_probes_approved" => true, "no_inference_approved" => true,
        "no_network_approved" => true, "independent_limits_verified" => true
      }
    }
  end

  def write_authorization(root, value)
    path = File.join(root, "authorization.json")
    bytes = JSON.pretty_generate(value) + "\n"
    File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |file| file.write(bytes) }
    File.chmod(0o600, path)
    [path, bytes, Digest::SHA256.hexdigest(bytes)]
  end

  def process_result(stdout: +"".b, stderr: +"".b, code: 0)
    VibeLauncher::CommandRunner::Result.new(
      argv: ["fake"], stdout: stdout, stderr: stderr,
      status: FakeStatus.new(code, nil), pid: 1234,
      timed_out: false, interrupted: false,
      stdout_truncated: false, stderr_truncated: false
    )
  end

  def private_directory(path)
    FileUtils.mkdir_p(path)
    File.chmod(0o700, path)
  end

  def private_file(path, bytes)
    File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |file| file.write(bytes) }
    File.chmod(0o600, path)
  end
end

class H07AAuthorizationTest < Minitest::Test
  include H07ATestHelpers

  def test_hash_binding_and_probe_placeholders
    Dir.mktmpdir("h07a-auth") do |root|
      path, _bytes, sha = write_authorization(root, valid_authorization(root))
      authorization = H07A::Authorization.load(path: path, expected_sha256: sha)
      run_root = File.join(root, "run")
      actual = [
        "/usr/bin/ruby", File.join(root, "h07a_probe.rb"), "--authorization", path,
        "--authorization-sha256", sha, "--root", run_root, "--execute"
      ]
      assert_equal actual, authorization.verify_probe!(actual, root: run_root)
      assert_raises(H07A::ObserverError) do
        authorization.verify_probe!(actual.dup.tap { |argv| argv[-1] = "--other" }, root: run_root)
      end
      assert_raises(H07A::ObserverError) do
        H07A::Authorization.load(path: path, expected_sha256: "0" * 64)
      end
    end
  end

  def test_unresolved_placeholder_fails_closed
    Dir.mktmpdir("h07a-placeholder") do |root|
      value = valid_authorization(root)
      value["approval"]["approved_argv"] << "${unapproved}"
      path, _bytes, sha = write_authorization(root, value)
      authorization = H07A::Authorization.load(path: path, expected_sha256: sha)
      assert_raises(H07A::ObserverError) do
        authorization.verify_probe!([], root: File.join(root, "run"))
      end
    end
  end

  def test_independent_verifier_exact_argv
    Dir.mktmpdir("h07a-verifier-auth") do |root|
      path, _bytes, sha = write_authorization(root, valid_authorization(root))
      run_root = File.join(root, "run")
      output = File.join(root, "report.json")
      actual = [
        "/usr/bin/ruby", File.join(root, "h07a_verify.rb"), "--authorization", path,
        "--authorization-sha256", sha, "--root", run_root, "--report", output, "--execute"
      ]
      authority = H07AVerify::Authority.new(
        path: path, expected_sha256: sha, actual_argv: actual, root: run_root, output: output
      )
      assert_equal actual, authority.verifier_argv
      assert_raises(H07AVerify::Error) do
        H07AVerify::Authority.new(
          path: path, expected_sha256: sha, actual_argv: actual.take(actual.length - 1),
          root: run_root, output: output
        )
      end
    end
  end

  def test_generated_launcher_authority_accepts_prompt_and_refuses_newline
    Dir.mktmpdir("h07a-launcher-authority") do |temporary|
      root = File.realpath(temporary)
      source = File.join(root, "source")
      private_directory(source)
      private_file(File.join(source, "AGENTS.md"), "dummy project context\n")

      git = File.join(root, "fake-git")
      vibe = File.join(root, "fake-vibe")
      [git, vibe].each do |path|
        private_file(path, "not executed\n")
        File.chmod(0o700, path)
      end
      authority = valid_authorization(root)
      authority["executables"]["git"] = { "path" => git, "sha256" => Digest::SHA256.file(git).hexdigest }
      path, _bytes, sha = write_authorization(root, authority)
      authorization = H07A::Authorization.load(path: path, expected_sha256: sha)
      harness = H07A::Harness.new(authorization: authorization, actual_argv: [], root: File.join(root, "run"))
      value = harness.send(:launcher_authorization, source, "a" * 40, vibe, true, false)

      # Exercise the real authorization parser, without creating a launcher
      # evidence directory or running any Git/Vibe subprocess.
      inner_root = File.join(root, "inner")
      private_directory(inner_root)
      inner_path, _bytes, _sha = write_authorization(inner_root, value)
      launcher = VibeLauncher::Launcher.new(
        authorization_path: inner_path, evidence_dir: File.join(root, "launcher"), runner: Object.new
      )
      assert_equal inner_path, launcher.send(:load_authorization)
      assert_equal "H07A no-inference preflight only. Make no model request.", value["prompt"]

      value["prompt"] += "\n"
      write_authorization(inner_root, value)
      error = assert_raises(VibeLauncher::Error) { launcher.send(:load_authorization) }
      assert_equal "invalid prompt", error.message
    end
  end

  def test_prototype_hash_is_required
    Dir.mktmpdir("h07a-prototype-auth") do |root|
      value = valid_authorization(root)
      value["harness"].delete("prototype_sha256")
      path, _bytes, sha = write_authorization(root, value)
      assert_raises(H07A::ObserverError) do
        H07A::Authorization.load(path: path, expected_sha256: sha)
      end
    end
  end

  def test_invalid_limits_fail_closed
    invalid_values = [
      ["command_seconds", 31], ["timeout_probe_seconds", 10.0],
      ["ready_seconds", 0], ["ready_seconds", 11],
      ["post_exit_grace_seconds", 31], ["wall_clock_seconds", 5],
      ["wall_clock_seconds", 3601]
    ]
    invalid_values.each do |key, invalid|
      Dir.mktmpdir("h07a-limit") do |root|
        value = valid_authorization(root)
        value["limits"][key] = invalid
        path, _bytes, sha = write_authorization(root, value)
        assert_raises(H07A::ObserverError, "#{key}=#{invalid}") do
          H07A::Authorization.load(path: path, expected_sha256: sha)
        end
      end
    end
  end

  def test_false_approval_declarations_fail_before_argv_comparison
    %w[physical_probes_approved no_inference_approved no_network_approved
       independent_limits_verified].each do |key|
      Dir.mktmpdir("h07a-declaration") do |root|
        value = valid_authorization(root)
        value["approval"][key] = false
        path, _bytes, sha = write_authorization(root, value)
        authorization = H07A::Authorization.load(path: path, expected_sha256: sha)
        assert_raises(H07A::ObserverError, key) do
          authorization.verify_probe!([], root: File.join(root, "run"))
        end
      end
    end
  end
end

class H07ACliTest < Minitest::Test
  def test_probe_cli_refuses_missing_execute
    out = StringIO.new
    err = StringIO.new
    assert_equal 2, H07A::CLI.run([], out: out, err: err)
    assert_empty out.string
    assert_includes err.string, "usage:"
  end

  def test_verifier_cli_refuses_missing_execute
    out = StringIO.new
    err = StringIO.new
    assert_equal 2, H07AVerify::CLI.run([], out: out, err: err)
    assert_empty out.string
    assert_includes err.string, "usage:"
  end
end

class H07AEvidenceTest < Minitest::Test
  include H07ATestHelpers

  def test_relative_path_and_symlink_refusal
    Dir.mktmpdir("h07a-paths") do |root|
      assert H07A::Util.safe_relative?("examples/vibe_launcher/prototype.rb")
      ["/absolute", "../escape", "a/../b", "a//b", "./a", "a\n"].each do |path|
        refute H07A::Util.safe_relative?(path), path.inspect
      end
      evidence = File.join(root, "evidence")
      outside = File.join(root, "outside")
      private_directory(evidence)
      private_directory(outside)
      sentinel = File.join(outside, "sentinel")
      private_file(sentinel, "unchanged\n")
      File.symlink(outside, File.join(evidence, "link"))
      writer = H07A::Evidence.new(evidence)
      assert_raises(H07A::ObserverError) { writer.ensure_directory("link/child") }
      assert_raises(H07A::ObserverError) { writer.write("link", "replacement") }
      assert_equal "unchanged\n", File.binread(sentinel)
      assert_raises(H07A::ObserverError) { writer.manifest }
    end
  end

  def test_append_only_and_raw_modes
    Dir.mktmpdir("h07a-evidence") do |root|
      private_directory(root)
      writer = H07A::Evidence.new(root)
      writer.write("raw.bin", "\x00\xFF".b)
      assert_raises(H07A::ObserverError) { writer.write("raw.bin", "replacement") }
      assert_equal "\x00\xFF".b, File.binread(File.join(root, "raw.bin"))
      assert_equal 0o600, File.lstat(File.join(root, "raw.bin")).mode & 0o777
      manifest = writer.manifest
      assert_equal ["raw.bin"], manifest["artifacts"].map { |entry| entry["path"] }
    end
  end
end

class H07AObserverParsingTest < Minitest::Test
  include H07ATestHelpers

  def test_ps_parser_preserves_command_and_rejects_malformed_input
    line = "  123   45  123 Wed Dec 23 16:40:00 2026 /usr/bin/ruby helper.rb arg with spaces\n"
    expected = {
      "pid" => 123, "ppid" => 45, "pgid" => 123,
      "lstart" => "Wed Dec 23 16:40:00 2026",
      "command" => "/usr/bin/ruby helper.rb arg with spaces"
    }
    assert_equal [expected], H07A::ProcessObserver.parse_ps(line)
    assert_equal [expected], H07AVerify::Util.parse_ps(line)
    assert_raises(H07A::ObserverError) { H07A::ProcessObserver.parse_ps("not ps output\n") }
    assert_raises(H07AVerify::Error) { H07AVerify::Util.parse_ps("not ps output\n") }
  end

  class FakeObserverHarness
    attr_reader :observation

    def initialize(result)
      @result = result
    end

    def executable(_name)
      "/usr/bin/pgrep"
    end

    def fixture_root
      "/tmp"
    end

    def run_command(_argv, **_options)
      H07A::CommandOutcome.new(result: @result, capture: "capture.json")
    end

    def record_observation(_case_id, observation)
      @observation = observation
    end
  end

  def test_pgrep_status_and_child_list_must_agree
    valid = FakeObserverHarness.new(process_result(stdout: "10\n11\n10\n", code: 0))
    observation = H07A::ProcessObserver.new(valid).children(100, "A0")
    assert_equal [10, 11], observation["children"]
    invalid = FakeObserverHarness.new(process_result(stdout: "10\n", code: 1))
    assert_raises(H07A::ObserverError) do
      H07A::ProcessObserver.new(invalid).children(100, "A0")
    end
  end
end

class H07AVerifierManifestTest < Minitest::Test
  include H07ATestHelpers

  def verifier_for(root, result)
    verifier = H07AVerify::Verification.allocate
    verifier.instance_variable_set(:@evidence, root)
    verifier.instance_variable_set(:@result, result)
    verifier
  end

  def write_result(root, artifacts, directories = [])
    private_file(File.join(root, "result.json"), JSON.pretty_generate(
      "artifacts" => artifacts, "directories" => directories
    ) + "\n")
    { "artifacts" => artifacts, "directories" => directories }
  end

  def artifact(path, bytes)
    { "path" => path, "bytes" => bytes.bytesize,
      "sha256" => Digest::SHA256.hexdigest(bytes), "mode" => 0o600 }
  end

  def test_valid_manifest
    Dir.mktmpdir("h07a-manifest-valid") do |root|
      private_directory(root)
      bytes = "abc\n"
      private_file(File.join(root, "a.json"), bytes)
      result = write_result(root, [artifact("a.json", bytes)])
      verifier = verifier_for(root, result)
      assert verifier.send(:verify_manifest)
    end
  end

  def test_extra_missing_duplicate_and_traversing_manifest_entries_fail
    Dir.mktmpdir("h07a-manifest-extra") do |root|
      private_directory(root)
      private_file(File.join(root, "extra"), "extra")
      result = write_result(root, [])
      assert_raises(H07AVerify::Error) { verifier_for(root, result).send(:verify_manifest) }
    end
    Dir.mktmpdir("h07a-manifest-missing") do |root|
      private_directory(root)
      missing = artifact("missing", "missing")
      result = write_result(root, [missing])
      assert_raises(H07AVerify::Error) { verifier_for(root, result).send(:verify_manifest) }
    end
    Dir.mktmpdir("h07a-manifest-duplicate") do |root|
      private_directory(root)
      bytes = "a"
      private_file(File.join(root, "a"), bytes)
      entry = artifact("a", bytes)
      result = write_result(root, [entry, entry.dup])
      assert_raises(H07AVerify::Error) { verifier_for(root, result).send(:verify_manifest) }
    end
    Dir.mktmpdir("h07a-manifest-traversing") do |root|
      private_directory(root)
      entry = artifact("../escape", "escape")
      result = write_result(root, [entry])
      assert_raises(H07AVerify::Error) { verifier_for(root, result).send(:verify_manifest) }
    end
  end

  def test_symlinked_manifest_entry_fails
    Dir.mktmpdir("h07a-manifest-link") do |root|
      private_directory(root)
      outside = File.join(root, "outside")
      private_file(outside, "outside")
      File.symlink(outside, File.join(root, "link"))
      result = write_result(root, [])
      assert_raises(H07AVerify::Error) { verifier_for(root, result).send(:verify_manifest) }
    end
  end
end

class H07AStatusAndCleanupTest < Minitest::Test
  include H07ATestHelpers

  def harness_with_cases
    harness = H07A::Harness.allocate
    cases = H07A::CASE_IDS.to_h { |id| [id, { "status" => "PASS" }] }
    harness.instance_variable_set(:@cases, cases)
    harness.instance_variable_set(:@fatal_kind, nil)
    harness.instance_variable_set(:@qualification_blocker, nil)
    harness.instance_variable_set(:@errors, [])
    harness
  end

  def test_not_run_and_qualification_blocker_status_rules
    harness = harness_with_cases
    assert_equal "PENDING_VERIFICATION", harness.send(:overall_status)
    harness.instance_variable_get(:@cases)["A5"] = { "status" => "NOT RUN" }
    assert_equal "BLOCKED", harness.send(:overall_status)
    harness.instance_variable_get(:@cases)["A5"] = { "status" => "PASS" }
    harness.instance_variable_set(:@qualification_blocker, "A9 survived")
    assert_equal "FAIL", harness.send(:overall_status)
  end

  def test_fatal_fail_is_not_downgraded_during_ensure
    harness = harness_with_cases
    harness.send(:record_fatal, "FAIL", "first")
    harness.send(:record_fatal, "BLOCKED", "later")
    assert_equal "FAIL", harness.instance_variable_get(:@fatal_kind)
    assert_equal ["first", "later"], harness.instance_variable_get(:@errors)
  end

  class IdentityObserver
    def initialize(record)
      @record = record
    end

    def observe(_pid, _case_id)
      { "alive" => true, "record" => @record }
    end
  end

  def test_cleanup_refuses_identity_mismatch_without_signaling
    harness = H07A::Harness.allocate
    known = { "pid" => 123, "ppid" => 1, "pgid" => 123,
              "lstart" => "Wed Dec 23 16:40:00 2026", "command" => "owned-helper" }
    reused = known.merge("lstart" => "Thu Dec 24 16:40:00 2026")
    harness.instance_variable_set(:@identities, { 123 => known })
    harness.instance_variable_set(:@observer, IdentityObserver.new(reused))
    harness.instance_variable_set(:@case_data, Hash.new { |hash, key| hash[key] = {} })
    assert_raises(H07A::ObserverError) { harness.send(:cleanup_pid, 123, "A9", "test") }
    cleanup = harness.instance_variable_get(:@case_data)["A9"]["cleanup"]
    assert_equal false, cleanup["identity_revalidated"]
    assert_empty cleanup["signals"]
    assert_raises(H07A::ObserverError) { harness.send(:cleanup_pid, Process.pid, "A9", "test") }
  end

  def test_cleanup_refuses_identity_outside_disposable_root
    harness = H07A::Harness.allocate
    pid = Process.pid + 1000
    known = { "pid" => pid, "ppid" => 1, "pgid" => pid,
              "lstart" => "Wed Dec 23 16:40:00 2026",
              "command" => "/usr/bin/ruby /tmp/not-owned/helper.rb" }
    harness.instance_variable_set(:@root, "/tmp/owned")
    harness.instance_variable_set(:@identities, { pid => known })
    harness.instance_variable_set(:@observer, IdentityObserver.new(known))
    harness.instance_variable_set(:@current_case, "A9")
    cleanup_called = false
    harness.define_singleton_method(:cleanup_pid) { |*_args| cleanup_called = true }
    error = assert_raises(H07A::ObserverError) { harness.send(:cleanup_remaining) }
    assert_includes error.message, "disposable helper identity"
    assert_equal false, cleanup_called
  end

  # Exercises run orchestration with in-memory finalizers and no child processes.
  class RunHarness < H07A::Harness
    attr_reader :events, :out, :err

    # Initializes only the state used by run and its ensure finalizers.
    def initialize(prepare_error: nil, cleanup_error: nil, evidence_error: nil, interrupt: false)
      @prepare_error = prepare_error
      @cleanup_error = cleanup_error
      @evidence_error = evidence_error
      @interrupt = interrupt
      @events = []
      @out = StringIO.new
      @err = StringIO.new
      @root = "/unused"
      @cases = H07A::CASE_IDS.to_h { |id| [id, { "status" => "NOT RUN" }] }
      @errors = []
      @limits = { "wall_clock_seconds" => 60 }
      @started_monotonic = H07A::Util.monotonic
      @stop = false
      @fatal_kind = nil
      @qualification_blocker = nil
      @evidence_finalized = false
      @original_umask = nil
    end

    # Stops before physical cases, optionally raising the injected failure.
    def prepare
      @events << :prepare
      raise @prepare_error if @prepare_error
      raise Interrupt if @interrupt
      @stop = true
    end

    # Records cleanup and optionally raises the injected failure.
    def cleanup_remaining
      @events << :cleanup
      raise @cleanup_error if @cleanup_error
    end

    # Records the repository/outside finalizer without touching either tree.
    def finish_repository_and_outside
      @events << :repository
    end

    # Records evidence finalization and optionally raises the injected failure.
    def finish_evidence
      @events << :evidence
      raise @evidence_error if @evidence_error
      @result = { "status" => overall_status }
      @evidence_finalized = true
    end

    # Returns an unused path for the JSON summary.
    def result_path
      "/unused/result.json"
    end
  end

  def test_run_preserves_finalization_order_and_exit_status
    scenarios = [
      [{ prepare_error: RuntimeError.new("prepare") }, 2, "BLOCKED"],
      [{ cleanup_error: RuntimeError.new("cleanup") }, 1, "FAIL"],
      [{ evidence_error: RuntimeError.new("evidence") }, 2, "BLOCKED"],
      [{ interrupt: true }, 130, "BLOCKED"]
    ]
    scenarios.each do |options, expected_code, expected_status|
      harness = RunHarness.new(**options)
      assert_equal expected_code, harness.run
      assert_equal %i[prepare cleanup repository evidence], harness.events
      assert_equal expected_status, JSON.parse(harness.out.string)["status"]
    end
  end
end

class H07AVerifierReportTest < Minitest::Test
  include H07ATestHelpers

  FakeAuthority = Struct.new(:sha256, :verifier_argv)

  def test_recorded_a9_failure_can_have_valid_evidence_without_qualification
    Dir.mktmpdir("h07a-report") do |root|
      private_directory(root)
      cases = H07A::CASE_IDS.to_h do |id|
        [id, { "status" => id == "A10" ? "NOT RUN" : "PASS" }]
      end
      verifier = H07AVerify::Verification.allocate
      verifier.instance_variable_set(:@auth, {
        "run_id" => "h07a-test-001", "harness" => { "verifier_sha256" => "4" * 64 }
      })
      verifier.instance_variable_set(:@authority, FakeAuthority.new("2" * 64, ["ruby", "verify"]))
      verifier.instance_variable_set(:@result, {
        "cases" => cases, "status" => "FAIL", "qualification_blocker" => "A9 survived"
      })
      verifier.instance_variable_set(:@result_sha256, "3" * 64)
      verifier.instance_variable_set(:@errors, [])
      verifier.instance_variable_set(:@pending, [])
      verifier.instance_variable_set(:@internal_pass, true)
      verifier.instance_variable_set(:@live_checks, 7)
      verifier.instance_variable_set(:@evidence, File.join(root, "evidence"))
      report_path = File.join(root, "report.json")
      verifier.instance_variable_set(:@report, report_path)
      verifier.send(:write_report)
      report = JSON.parse(File.binread(report_path))
      assert_equal "PASS", report["status"]
      assert_equal "PASS", report["evidence_integrity"]
      assert_equal true, report["evidence_accepted"]
      assert_equal false, report["qualification_accepted"]
      assert_equal false, report["accepted"]
      assert_equal "PASS", report["a10"]["status"]
      assert_equal false, report["present_day_process_absence_claimed"]
    end
  end
end

# Exercises the independent verifier's case-status contract without physical probes.
class H07AVerifierCaseStatusTest < Minitest::Test
  # Accepts the pending A10 sentinel, rejects split tokens, and preserves the A10 gate.
  def test_verifier_case_status_validation
    cases = H07AVerify::CASE_IDS.to_h { |id| [id, { "status" => "NOT RUN" }] }
    verifier = H07AVerify::Verification.allocate
    verifier.instance_variable_set(:@result, { "cases" => cases })
    verifier.instance_variable_set(:@manifest_paths, [])

    verifier.send(:verify_cases)

    %w[NOT RUN].each do |invalid_status|
      cases["A0"]["status"] = invalid_status
      error = assert_raises(H07AVerify::Error) { verifier.send(:verify_cases) }
      assert_equal "invalid case status: A0", error.message
    end

    cases["A0"]["status"] = "NOT RUN"
    cases["A10"]["status"] = "PASS"
    error = assert_raises(H07AVerify::Error) { verifier.send(:verify_cases) }
    assert_equal "harness performed A10", error.message
  end
end

# Exercises the A1 environment contract on the probe and independent verifier
# without launching processes or writing physical probe evidence.
class H07AA1EnvironmentTest < Minitest::Test
  EXPECTED = %w[H07A_RECORD HOME LANG LC_ALL PATH TMPDIR].freeze
  CF_KEY = "__CF_USER_TEXT_ENCODING"

  def test_probe_and_verifier_accept_only_observed_darwin_startup_key
    cases = [
      [EXPECTED, "darwin", true],
      [(EXPECTED + [CF_KEY]).sort, "darwin", true],
      [EXPECTED, "linux", true],
      [(EXPECTED + [CF_KEY]).sort, "linux", false],
      [(EXPECTED + ["H07A_AMBIENT_SENTINEL"]).sort, "darwin", false],
      [(EXPECTED + [CF_KEY, "API_KEY"]).sort, "darwin", false],
      [(EXPECTED - ["HOME"] + [CF_KEY]).sort, "darwin", false],
      [(EXPECTED + [CF_KEY, CF_KEY]).sort, "darwin", false],
      [nil, "darwin", false]
    ]
    cases.each do |observed, host, accepted|
      assert_equal accepted, H07A::Util.a1_environment_matches?(observed, EXPECTED, host_os: host)
      verifier = a1_verifier(observed, host)
      if accepted
        verifier.send(:verify_a1, { "checks" => { "environment" => true } })
      else
        assert_raises(H07AVerify::Error) do
          verifier.send(:verify_a1, { "checks" => { "environment" => true } })
        end
      end
    end
  end

  def test_verifier_rejects_extra_supplied_key_and_missing_environment_check
    verifier = a1_verifier(EXPECTED, "darwin", supplied: (EXPECTED + [CF_KEY]).sort)
    assert_raises(H07AVerify::Error) do
      verifier.send(:verify_a1, { "checks" => { "environment" => true } })
    end
    verifier = a1_verifier(EXPECTED, "darwin")
    assert_raises(H07AVerify::Error) do
      verifier.send(:verify_a1, { "checks" => {} })
    end
  end

  private

  # Builds the verifier's in-memory A1 evidence inputs for a single scenario.
  def a1_verifier(observed, host, supplied: EXPECTED)
    verifier = H07AVerify::Verification.allocate
    verifier.instance_variable_set(:@result, {
      "commands" => [{ "case_id" => "A1", "environment_keys" => supplied }]
    })
    records = {
      "cases/A1/argv-record.json" => { "environment_keys" => observed },
      "host.json" => { "host_os" => host }
    }
    verifier.instance_variable_set(:@manifest_paths, records.keys)
    verifier.define_singleton_method(:read_json_artifact) { |relative| records.fetch(relative) }
    verifier
  end
end

class H07AStaticRestrictionTest < Minitest::Test
  def test_verifier_has_no_process_or_network_execution_primitives
    source = File.binread(File.expand_path("../h07a_verify.rb", __dir__))
    refute_match(/Process\.(?:spawn|kill)|Kernel\.(?:system|exec)|Open3|Net::HTTP|TCPSocket|UDPSocket|IO\.popen/, source)
    assert_match(/Socket\.gethostname/, source)
  end

  def test_owned_helpers_are_finite_and_have_no_network_primitives
    source = H07A::Harness::HELPER_TEMPLATE
    assert_match(/deadline\(90\)/, source)
    assert_match(/sleep 90/, source)
    refute_match(/Net::HTTP|TCPSocket|UDPSocket|Open3|Kernel\.(?:system|exec)/, source)
  end
end
