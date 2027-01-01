# frozen_string_literal: true

require "socket"
require_relative "../../examples/vibe_launcher/prototype"
require_relative "native_vibe_shell"

module AgentCodingTool
  # Native ACT adapter for Vibe 3.2.9 with optional physically confined Bash.
  # ACT owns reservations and worktrees; no Git administrative files or ambient
  # configuration enter the worker's ordinary-file workspace.
  class NativeVibeWorker < VibeLauncher::Launcher
    SCHEMA = "act-vibe-authorization/v1"
    POLICY_SCHEMA = "act-vibe-policy/v1"
    CREDENTIAL_ENV = "H03_ACT_API_KEY"
    MODEL = {
      "alias" => "mistral-5-0-flash", "name" => "mistral-5-0-flash",
      "provider" => "mistral", "api_base" => "https://api.mistral.ai/v1",
      # Provider model capacity (256K), not an ACT session or pilot output budget.
      "max_context_length" => 1_000_000, "max_output_tokens" => 256_000,
      "input_price_per_million" => 0.21, "output_price_per_million" => 0.6,
      "cached_input_price_per_million" => 0.025
    }.freeze
    LIMIT_KEYS = %w[max_turns max_tokens max_price_usd time_limit_seconds wall_clock_seconds].freeze
    INPUT_LIMIT = 32 * 1024 * 1024
    EVIDENCE_LIMIT = 128 * 1024 * 1024

    attr_reader :authorization_digest, :evidence_dir, :policy_digest

    # Loads the standing private host policy and local credential without
    # sourcing shell code. --vibe explicitly requests one attempt under it.
    # No child starts, no checkout or lifecycle resource is created here.
    def initialize(out:, err:, runner: nil)
      @policy_path = File.join(ENV.fetch("HOME"), ".vibe", ".env")
      @policy_bytes, @local_key = read_policy_file
      @policy_digest = Digest::SHA256.hexdigest(@policy_bytes)
      @policy = JSON.parse(@policy_bytes)
      VibeLauncher::Validate.fields(@policy, %w[schema host executables runtime_files model limits approval],
                                    "ACT Vibe policy", optional: %w[repositories shell])
      unless @policy["schema"] == POLICY_SCHEMA && @policy["host"] == Socket.gethostname
        raise InvalidState, "launch Vibe: policy schema or execution host mismatch"
      end
      raise InvalidState, "launch Vibe: model differs from qualified model" unless @policy["model"] == MODEL
      @shell_policy = @policy["shell"]
      @repository_policy = @policy.fetch("repositories", {})
      unless @repository_policy.is_a?(Hash)
        raise InvalidState, "launch Vibe: repository scope overrides must be an object"
      end
      super(authorization_path: @policy_path, evidence_dir: nil, execute: true,
            env: { CREDENTIAL_ENV => @local_key }, out: out, err: err,
            runner: runner || VibeLauncher::CommandRunner.new(on_spawn: ->(pid) { @on_worker_spawn&.call(pid) if @executing }))
      @authorization = @policy.slice("executables", "runtime_files", "model", "limits", "approval")
                            .merge("schema" => SCHEMA, "credential_env" => CREDENTIAL_ENV,
                                   "policy_sha256" => @policy_digest)
      validate_executable_authorization
      validate_model_authorization
      validate_limits_authorization
      validate_approval_authorization
      unless @approval.values_at("real_execution_approved", "independent_limits_verified", "physical_no_shell_probes_passed").all? &&
             !@approval.fetch("environment").empty? && !@approval.fetch("evidence").empty?
        raise InvalidState, "launch Vibe: explicit restricted-execution approval required in private policy"
      end
      @runtime_files = @authorization.fetch("runtime_files")
      unless @runtime_files.is_a?(Hash) && !@runtime_files.empty?
        raise InvalidState, "launch Vibe: exact runtime file hashes required"
      end
      expected_runtime = %w[mistral_vibe-3.2.9.dist-info/RECORD mistralai_vibe_harness-0.1.53.dist-info/RECORD
                            mistralai_vibe_local_harness/vibe/adapters/generic/_openai_chat.py]
      unless expected_runtime.all? { |suffix| @runtime_files.keys.count { |path| path.end_with?("/#{suffix}") } == 1 }
        raise InvalidState, "launch Vibe: Vibe/harness/replay-patch identities required"
      end
      @runtime_files.each_value { |digest| VibeLauncher::Validate.digest(digest, "runtime SHA-256") }
      if @policy.key?("shell")
        NativeVibeShell.verify_policy!(@shell_policy, @runtime_files)
        unless @approval["physical_shell_probes_passed"] == true
          raise VibeLauncher::Error, "Vibe confined shell approval required"
        end
        @authorization["shell"] = @shell_policy
      end
      verify_executables
      refuse_managed_files
    rescue JSON::ParserError
      raise InvalidState, "launch Vibe: malformed policy JSON"
    rescue VibeLauncher::Error, SystemCallError => error
      raise InvalidState, "launch Vibe: #{error.message}"
    end

    # Binds the prepared ACT prompt and all repository scopes to the exact
    # tracked bytes allowed by ACT task access and optional standing overrides.
    # Creates only a fresh private worker copy,
    # then runs the credential-free qualified version/help checks. Returns argv.
    def prepare!(report:, prompt:, fixture:, on_spawn:)
      @entries = report.fetch("worktrees").fetch("entries")
      @on_worker_spawn = on_spawn
      @requested_evidence_dir = File.join(fixture, "vibe")
      unless report["host_identity"] && report.dig("host_identity", "hostname") == @policy.fetch("host") &&
             Digest::SHA256.hexdigest(prompt) == report.fetch("prompt_sha256")
        raise InvalidState, "launch Vibe: prepared host or prompt changed"
      end
      @authorization.merge!(report.slice("task_id", "prepared_at", "prompt_sha256", "host_identity", "invocation_id"))
      prepare_evidence_dir
      @repository = @workspace
      select_scopes!(report.fetch("task_id"))
      @authorization["repositories"] = @scopes
      @authorization["prompt"] = VibeLauncher::Validate.utf8(prompt, "ACT prompt") + execution_envelope
      raise InvalidState, "launch Vibe: prompt exceeds qualified bound" if @authorization["prompt"].bytesize > 65_536
      @source_before = read_source_state
      @scopes.each do |name, scope|
        @out.puts "Vibe source scope #{name}: #{scope.fetch('scope_source')}; #{scope.fetch('access')}; " \
                  "#{scope.fetch('files').size} eligible tracked files available to the model"
      end
      copy_source
      if @shell_policy
        writers = @entries.select { |entry| entry["access"] == "write" }.map { |entry| File.join(@workspace, entry.fetch("name")) }
        @shell = NativeVibeShell.new(policy: @shell_policy, workspace: @workspace, writers: writers,
                                    evidence_dir: @evidence_dir, runner: @runner, env: git_env)
        @authorization["shell_binding"] = @shell.authorization
      end
      write_inputs
      preflight_vibe
      @argv = build_argv
      forbidden = VibeLauncher::FORBIDDEN_ARGV - (@shell ? ["--agent-socket"] : [])
      raise VibeLauncher::Error, "forbidden Vibe argv" unless (@argv & forbidden).empty?
      authorize_execution
      # A unique host-owned authorization is generated for this invocation,
      # not reusable by another task or attempt. Never retain the .env or key.
      @authorization_bytes = JSON.pretty_generate(@authorization.reject { |key, _| key == "prompt" }.merge(
        "argv" => @argv, "effective_prompt_sha256" => Digest::SHA256.file(@prompt_file).hexdigest)) + "\n"
      @authorization_digest = Digest::SHA256.hexdigest(@authorization_bytes)
      private_write(File.join(@evidence_dir, "authorization.json"), @authorization_bytes)
      @bound_inputs = [@prompt_file, @system_prompt_file, File.join(@vibe_home, "config.toml"),
                       File.join(@evidence_dir, "authorization.json"), *(@shell&.inputs || [])].to_h { |file| [file, Digest::SHA256.file(file).hexdigest] }
      @prepared = true
      @argv
    rescue VibeLauncher::Error, SystemCallError => error
      raise InvalidState, "launch Vibe: #{error.message}"
    end

    # Performs the one approved inference using the inherited bounded runner,
    # export/final parser and evidence finalization. The reservation precedes
    # this call; no retry or alternate worker exists.
    def run
      raise InvalidState, "launch Vibe: no authorized preflight" unless @prepared
      @prepared = false
      super
    end

    # Copies the final report/patch handoff to the host-owned flat evidence root.
    # Patches are generated and checked by host Git, never model shell commands.
    # All worktrees stay unchanged. Returns per-repository candidate metadata.
    def candidates!(run_dir)
      result = JSON.parse(File.binread(File.join(@evidence_dir, "result.json")))
      unless result.values_at("status", "inference_attempts", "exit_code") == ["success", 1, 0] &&
             result.fetch("redactions").none? { |name| name.start_with?("workspace/", "base/") }
        raise InvalidState, "launch Vibe: unsuccessful or redacted candidate bytes"
      end
      raise InvalidState, "launch Vibe: source changed after execution" unless read_source_state == @source_before
      changes = snapshot_tree(@workspace)
      raise InvalidState, "launch Vibe: nonregular workspace entry" unless changes.fetch("nonregular").empty?
      changes.fetch("files").each_key do |relative|
        name, path = relative.split("/", 2)
        scope = @scopes[name]
        unless scope && path
          raise InvalidState, "launch Vibe: unauthorized output path"
        end
        unless scope.fetch("files").key?(path)
          safe_input_path!(path)
          unless scope.fetch("access") == "write" && !@tracked_paths.fetch(name).include?(path) &&
                 path_allowed?(path, scope.fetch("new_paths"))
            raise InvalidState, "launch Vibe: unauthorized output path"
          end
        end
      end
      # Validate every reader before producing any proposed patch, even when
      # the reader follows a writer in the task's repository list.
      @entries.select { |entry| entry["access"] == "read_only" }.each do |entry|
        name = entry.fetch("name")
        original = @source_before.fetch("repositories").fetch(name).fetch("files")
        current = changes.fetch("files").select { |path, _| path.start_with?("#{name}/") }
                         .transform_keys { |path| path.delete_prefix("#{name}/") }
        unless original.transform_values { |file| file.fetch("sha256") } == current.transform_values { |file| file.fetch("sha256") }
          raise InvalidState, "launch Vibe: read-only input changed: #{name}"
        end
      end
      self.class.evidence_files(@evidence_dir)
      baseline = snapshot_tree(File.join(@evidence_dir, "base"))
      expected = @source_before.fetch("repositories").flat_map do |name, repo|
        repo.fetch("files").map { |path, file| ["#{name}/#{path}", file.fetch("sha256")] }
      end.to_h
      unless baseline.fetch("nonregular").empty? && baseline.fetch("files").transform_values { |file| file.fetch("sha256") } == expected
        raise InvalidState, "launch Vibe: candidate baseline tree changed"
      end
      patches = {}
      patch_bytes = {}
      @entries.each do |entry|
        name = entry.fetch("name")
        original = @source_before.fetch("repositories").fetch(name).fetch("files")
        current = changes.fetch("files").select { |path, _| path.start_with?("#{name}/") }
                         .transform_keys { |path| path.delete_prefix("#{name}/") }
        next if entry["access"] == "read_only"
        # Preserve tracked executable modes; Vibe evidence redaction normalizes
        # file permissions. Only content changes and explicitly approved new
        # paths are candidates, never worker-originated mode changes.
        original.each do |path, file|
          baseline = File.join(@evidence_dir, "base", name, path)
          unless File.file?(baseline) && !File.symlink?(baseline) &&
                 Digest::SHA256.file(baseline).hexdigest == file.fetch("sha256")
            raise InvalidState, "launch Vibe: candidate baseline changed"
          end
          File.chmod(file.fetch("mode"), baseline)
          File.chmod(file.fetch("mode"), File.join(@workspace, name, path)) if current.key?(path)
        end
        # Git no-index compares only the selected ordinary files. Its headers
        # have fixed safe ASCII prefixes; never rewrite the patch body.
        diff = git_result(@evidence_dir, "diff", "--no-index", "--binary", "--no-renames", "--no-ext-diff",
                          "--no-textconv", "--", "base/#{name}", "workspace/#{name}", codes: [0, 1])
        next if diff.code == 0 && diff.stdout.empty?
        raise InvalidState, "launch Vibe: invalid diff result" unless diff.code == 1 && !diff.stdout.empty?
        patch = root_relative_patch(diff.stdout, name)
        trial_path = File.join(@evidence_dir, "candidate-#{name}.patch")
        private_write(trial_path, patch)
        git_result(entry.fetch("path"), "apply", "--check", "--binary", trial_path)
        path = File.join(run_dir, "vibe-#{name}.patch")
        patch_bytes[path] = patch
        patches[name] = { "path" => path, "sha256" => Digest::SHA256.hexdigest(patch),
                          "base_sha" => entry.fetch("base_sha"), "apply_check" => "PASS", "tests" => "NOT RUN" }
      end
      raise InvalidState, "launch Vibe: source changed during candidate checks" unless read_source_state == @source_before
      patch_bytes.each { |path, bytes| private_write(path, bytes) }
      patches
    rescue VibeLauncher::Error, SystemCallError, JSON::ParserError => error
      raise InvalidState, "launch Vibe: #{error.message}"
    end

    # Records exact immutable bytes of every retained regular file, excluding
    # no journal or export. This flat manifest is bound to ACT recovery.
    def retain!(run_dir)
      path = File.join(run_dir, "vibe-evidence.json")
      files = self.class.evidence_files(@evidence_dir)
      private_write(path, JSON.pretty_generate("root" => @evidence_dir, "files" => files) + "\n")
      path
    end

    # Revalidates retained evidence before ACT closeout/retry. Directory and
    # manifest identities must match the recorded fixture; no repair occurs.
    def self.verify_retained!(report, run_dir)
      path = File.join(run_dir, "vibe-evidence.json")
      unless report["vibe_evidence_path"] == path && File.file?(path) && !File.symlink?(path)
        raise InvalidState, "history: missing Vibe evidence manifest"
      end
      fixture = report.fetch("fixture")
      root = File.join(fixture.fetch("path"), "vibe")
      stat = File.lstat(fixture.fetch("path"))
      unless !stat.symlink? && stat.directory? && File.realpath(fixture.fetch("path")) == fixture.fetch("path") &&
             [stat.dev, stat.ino, stat.uid] == fixture.values_at("device", "inode", "uid")
        raise InvalidState, "history: Vibe fixture identity changed"
      end
      manifest = JSON.parse(File.binread(path))
      unless manifest == { "root" => root, "files" => evidence_files(root) }
        raise InvalidState, "history: Vibe retained evidence changed"
      end
      # Preflight may write input snapshots and version/help captures, but it
      # never runs the worker, creates an export or finalizes worker evidence.
      if report["status"] == "preflight_abandoned"
        export = File.join(root, "export")
        execution_files = %w[run.stdout run.stderr result.json source-after.json workspace-after.json]
        if File.exist?(export) || File.symlink?(export) ||
           manifest.fetch("files").keys.any? { |name| execution_files.include?(name) || name.start_with?("candidate-") }
          raise InvalidState, "history: abandoned Vibe preflight contains worker execution evidence"
        end
      end
      if report["vibe_authorization_sha256"] || report["child_pid"]
        hash = manifest.dig("files", "authorization.json", "sha256")
        unless hash && hash == report["vibe_authorization_sha256"]
          raise InvalidState, "history: Vibe generated authorization identity changed"
        end
        authorization = JSON.parse(File.binread(File.join(root, "authorization.json")))
        keys = %w[task_id invocation_id prepared_at prompt_sha256 host_identity argv]
        unless authorization.values_at(*keys) == report.values_at(*keys) &&
               authorization["policy_sha256"] == report["vibe_policy_sha256"]
          raise InvalidState, "history: Vibe generated authorization differs from ACT attempt"
        end
      end
    end

    # Enumerates only regular nonsymlink files under a canonical private root.
    # Bounded hashing rejects damaged, externally linked or oversized retained
    # evidence. A hard-linked inode is accepted only when every link to it is
    # enumerated inside the root, so retained bytes have no alias outside it.
    def self.evidence_files(root)
      unless File.directory?(root) && File.realpath(root) == root && !File.symlink?(root)
        raise InvalidState, "launch Vibe: unsafe retained evidence root"
      end
      total = 0
      files = {}
      inodes = {}
      Find.find(root) do |path|
        stat = File.lstat(path)
        raise InvalidState, "launch Vibe: foreign evidence entry" unless stat.uid == Process.uid && !stat.symlink?
        next if stat.directory?
        raise InvalidState, "launch Vibe: nonregular/linked evidence" unless stat.file?
        entry = (inodes[[stat.dev, stat.ino]] ||= [0, stat.nlink])
        entry[0] += 1
        total += stat.size
        raise InvalidState, "launch Vibe: evidence exceeds retention bound" if total > EVIDENCE_LIMIT
        files[path.delete_prefix(root + "/")] = { "sha256" => Digest::SHA256.file(path).hexdigest, "bytes" => stat.size }
      end
      unless inodes.each_value.all? { |count, nlink| count == nlink }
        raise InvalidState, "launch Vibe: nonregular/linked evidence"
      end
      files
    end

    private

    # Native ACT has no default session/turn/price/time caps. Only explicit
    # finite values are passed through; the external prototype is unchanged.
    # Invalid values or inconsistent explicit deadlines refuse before launch.
    def validate_limits_authorization
      limits = @authorization.fetch("limits")
      VibeLauncher::Validate.fields(limits, [], "native Vibe limits", optional: LIMIT_KEYS)
      @limits = LIMIT_KEYS.to_h { |key| [key, limits[key]] }
      @authorization["limits"] = @limits
      unless @limits["max_turns"].nil?
        VibeLauncher::Validate.integer(@limits["max_turns"], "max_turns", minimum: 1, maximum: 1000)
      end
      unless @limits["max_tokens"].nil?
        VibeLauncher::Validate.integer(@limits["max_tokens"], "max_tokens", minimum: 1, maximum: 2**63 - 1)
      end
      %w[max_price_usd time_limit_seconds wall_clock_seconds].each do |key|
        VibeLauncher::Validate.number(@limits[key], key) unless @limits[key].nil?
      end
      if @limits["wall_clock_seconds"] && @limits["time_limit_seconds"] &&
         @limits["wall_clock_seconds"] <= @limits["time_limit_seconds"]
        raise VibeLauncher::Error, "wall clock must exceed the Vibe time limit"
      end
    end

    # A standing, independently enforced provider-side spend cap must be
    # operator-attested before omitting any H09 limit. This does not verify
    # Mistral's account settings or authorize a paid run by itself.
    def validate_approval_authorization
      super(optional: %w[provider_spend_cap_verified physical_shell_probes_passed])
      if @approval.key?("physical_shell_probes_passed")
        VibeLauncher::Validate.boolean(@approval["physical_shell_probes_passed"], "physical_shell_probes_passed")
      end
      if @approval.key?("provider_spend_cap_verified")
        VibeLauncher::Validate.boolean(@approval["provider_spend_cap_verified"], "provider_spend_cap_verified")
      end
      if @limits.values.any?(&:nil?) && @approval["provider_spend_cap_verified"] != true
        raise VibeLauncher::Error, "verified provider spending cap required when native limits are omitted"
      end
    end

    # Reads only literal selected assignments from the private Vibe dotenv.
    # No eval, sourcing, expansion, unrelated environment forwarding or logging.
    def read_policy_file
      stat = File.lstat(@policy_path)
      unless stat.file? && !stat.symlink? && File.realpath(@policy_path) == @policy_path &&
             stat.uid == Process.uid && (stat.mode & 0o077).zero? &&
             stat.size <= VibeLauncher::AUTHORIZATION_LIMIT
        raise InvalidState, "launch Vibe: ~/.vibe/.env must be a private regular realpath file"
      end
      values = {}
      File.binread(@policy_path).lines.each do |line|
        match = /\A[ \t]*(?:export[ \t]+)?(MISTRAL_API_KEY|ACT_VIBE_POLICY_JSON)[ \t]*=(.*)\z/n.match(line.chomp)
        next unless match
        name, value = match.captures
        raise InvalidState, "launch Vibe: duplicate selected dotenv assignment" if values.key?(name)
        value = value.strip
        if (value.start_with?("'") && value.end_with?("'")) || (value.start_with?('"') && value.end_with?('"'))
          value = value[1...-1]
        end
        values[name] = value
      end
      key, policy = values.values_at("MISTRAL_API_KEY", "ACT_VIBE_POLICY_JSON")
      unless key.is_a?(String) && key.match?(/\A[A-Za-z0-9_.+\/=:-]+\z/n) && policy.is_a?(String) && !policy.empty?
        raise InvalidState, "launch Vibe: private MISTRAL_API_KEY and ACT_VIBE_POLICY_JSON are required"
      end
      [VibeLauncher::Validate.utf8(policy, "ACT Vibe policy"), key]
    end

    # Normalizes standing exact-file/directory-prefix rules. The only dynamic
    # token is the already validated ACT task ID (for task-specific ACTD data).
    # '*' explicitly approves every otherwise safe tracked path in that repo.
    def path_rules(value, task_id)
      unless value.is_a?(Array) && value.all? { |rule| rule.is_a?(String) && !rule.empty? }
        raise VibeLauncher::Error, "invalid Vibe repository path rules"
      end
      value.map do |rule|
        expanded = rule.gsub('${task_id}', task_id)
        safe_input_path!(expanded.delete_suffix("/"), instruction: true) unless expanded == "*"
        expanded
      end.uniq
    end

    # Checks a literal relative path against the standing rules, no shell glob.
    def path_allowed?(path, rules)
      rules.any? { |rule| rule == "*" || (rule.end_with?("/") ? path.start_with?(rule) : path == rule) }
    end

    # Resolves selected source bytes from ACT's actual pinned worktrees.
    # The prepared task inventory is the repository authority; a configured
    # override narrows it and must match the remote. Broad rules exclude unsafe
    # input families, and a root AGENTS.md needs its standing exact-byte digest.
    # All actual selections and hashes are bound to the generated attempt record.
    def select_scopes!(task_id)
      @tracked_paths = {}
      @scopes = @entries.to_h do |entry|
        name, path = entry.values_at("name", "path")
        overridden = @repository_policy.key?(name)
        spec = @repository_policy.fetch(name) do
          { "remote_url" => entry.fetch("remote_url"), "paths" => ["*"], "new_paths" => ["*"] }
        end
        VibeLauncher::Validate.fields(spec, %w[remote_url paths new_paths], "Vibe policy repository", optional: %w[agents_md_sha256])
        unless spec.fetch("remote_url") == entry.fetch("remote_url")
          raise VibeLauncher::Error, "Vibe policy repository remote mismatch: #{name}"
        end
        paths = path_rules(spec.fetch("paths"), task_id)
        new_paths = entry.fetch("access") == "write" ? path_rules(spec.fetch("new_paths"), task_id) : []
        if spec["agents_md_sha256"]
          VibeLauncher::Validate.digest(spec.fetch("agents_md_sha256"), "approved AGENTS.md SHA-256")
        end
        tracked = git_result(path, "ls-files", "--stage", "-v", "-z").stdout.split("\0").to_h do |row|
          match = /\AH ([0-7]+) [0-9a-f]{40} 0\t(.+)\z/m.match(row)
          raise VibeLauncher::Error, "unsupported tracked entry: #{name}" unless match
          [match[2], match[1]]
        end
        @tracked_paths[name] = tracked.keys
        files = {}
        excluded = 0
        tracked.each do |relative, mode|
          next unless path_allowed?(relative, paths)
          begin
            safe_input_path!(relative, instruction: true)
            if relative == "AGENTS.md" && !spec["agents_md_sha256"]
              raise VibeLauncher::Error, "root AGENTS.md requires standing exact-byte approval"
            end
            raise VibeLauncher::Error, "nonregular tracked input" unless %w[100644 100755].include?(mode)
          rescue VibeLauncher::Error
            raise if paths.include?(relative)
            excluded += 1
            next
          end
          absolute = File.join(path, relative)
          stat = File.lstat(absolute)
          unless stat.file? && !stat.symlink? && stat.nlink == 1 && File.realpath(absolute) == absolute
            raise VibeLauncher::Error, "selected tracked input is not a regular file"
          end
          digest = Digest::SHA256.file(absolute).hexdigest
          if relative == "AGENTS.md" && digest != spec.fetch("agents_md_sha256")
            raise VibeLauncher::Error, "standing AGENTS.md approval changed"
          end
          files[relative] = digest
        end
        # Exact configured inputs must exist; a directory prefix can match zero
        # and the task still reports missing required task-specific inputs.
        if paths.any? { |rule| rule != "*" && !rule.end_with?("/") && !files.key?(rule) }
          raise VibeLauncher::Error, "explicit Vibe policy input unavailable"
        end
        [name, { "head" => entry.fetch("base_sha"), "access" => entry.fetch("access"), "files" => files,
                 "new_paths" => new_paths, "excluded_count" => excluded,
                 "scope_source" => overridden ? "standing override" : "prepared task default" }]
      end
    end

    # Native preflight is separate from this inherited execution/finalization
    # entry so no paid call is possible before ACT has reserved the task.
    def perform
      verify_executables
      refuse_managed_files
      bytes, key = read_policy_file
      unless bytes == @policy_bytes && key == @local_key
        raise VibeLauncher::Error, "private Vibe policy or credential changed before execution"
      end
      raise VibeLauncher::Error, "source changed before Vibe execution" unless read_source_state == @source_before
      raise VibeLauncher::Error, "workspace changed before Vibe execution" unless snapshot_tree(@workspace) == @workspace_before
      unless @bound_inputs.all? { |path, hash| assert_private_path(path) && Digest::SHA256.file(path).hexdigest == hash }
        raise VibeLauncher::Error, "Vibe prompt/system/config changed before execution"
      end
      @shell&.start
      @executing = true
      code = execute_once
      @shell&.stop
      @shell&.verify_completed! if code == 0
      code
    ensure
      @executing = false
      @shell&.stop
    end

    # Keeps qualified executable checks and also binds the installed runtime
    # (including harness RECORD and local replay patch) to operator evidence.
    def verify_executables
      super
      NativeVibeShell.verify_policy!(@shell_policy, @runtime_files) if @shell_policy
      @runtime_files.each do |path, digest|
        unless File.file?(path) && File.realpath(path) == path && !File.symlink?(path) &&
               Digest::SHA256.file(path).hexdigest == digest
          raise VibeLauncher::Error, "authorized Vibe runtime changed"
        end
      end
    end

    # Reuses the strict inherited success checks; the original journal remains
    # available for independent action-pair/metering review. Reject missing data.
    def validate_success_evidence(export)
      super
      usage = export.fetch("usage")
      unless usage.fetch("total_tokens") == usage.fetch("input_tokens") + usage.fetch("output_tokens") &&
             usage.fetch("cached_input_tokens") <= usage.fetch("input_tokens") &&
             (@limits.fetch("max_turns").nil? || export.fetch("steps") <= @limits.fetch("max_turns"))
        raise VibeLauncher::Error, "inconsistent Vibe usage/turn evidence"
      end
      paths = Dir.glob(File.join(@export_dir, "session", "**", "*.jsonl"))
      records = 0
      total = 0
      expected = []
      tools = final_response_tools
      paths.each do |path|
        assert_private_path(path)
        total += File.size(path)
        raise VibeLauncher::Error, "journal exceeds evidence bound" if total > EVIDENCE_LIMIT
        File.foreach(path) do |line|
          value = JSON.parse(VibeLauncher::Validate.utf8(line, "journal record"), allow_duplicate_key: false)
          raise VibeLauncher::Error, "invalid journal record" unless value.is_a?(Hash)
          expected.concat(VibeLauncher::FinalResponse.inspect_record(value, allowed_tools: tools, journal: true))
          records += 1
        end
      end
      raise VibeLauncher::Error, "missing journal records" if records.zero?
      VibeLauncher::FinalResponse.check_warnings(export.fetch("warnings", []), expected)
    end

    # Verifies retained-evidence integrity before the inherited in-place
    # credential redaction and permission normalization, so a hard link whose
    # inode has any alias outside the evidence root is refused before writing.
    def redact_evidence_files
      self.class.evidence_files(@evidence_dir)
      super
    end

    # Rewrites only Git's no-index file headers, never hunk or binary payload
    # bytes (a deletion can itself begin with "--- a/"). Paths are safe ASCII.
    def root_relative_patch(bytes, name)
      root = Regexp.escape(name)
      header = false
      bytes.lines.map do |line|
        if line.start_with?("diff --git ")
          header = true
          match = %r{\Adiff --git a/(?:base|workspace)/#{root}/([A-Za-z0-9_./-]+) b/(?:base|workspace)/#{root}/([A-Za-z0-9_./-]+)\n\z}n.match(line)
          raise VibeLauncher::Error, "unexpected Git diff header" unless match && match[1] == match[2]
          "diff --git a/#{match[1]} b/#{match[2]}\n".b
        elsif header && line.start_with?("@@ ", "GIT binary patch")
          header = false
          line
        elsif header && line.start_with?("--- a/", "+++ b/")
          match = %r{\A(--- a/|\+\+\+ b/)(?:base|workspace)/#{root}/([A-Za-z0-9_./-]+)\n\z}n.match(line)
          raise VibeLauncher::Error, "unexpected Git file header" unless match
          "#{match[1]}#{match[2]}\n".b
        else
          line
        end
      end.join
    end

    # Exact ACT prompt remains intact; a deterministic runtime envelope narrows
    # available capabilities without overriding task-specific restrictions.
    def execution_envelope
      tool_authority = if @shell_policy
                         "Use read_file, write_file, edit and Bash only within the physically confined copy. " \
                           "Run authorized focused local checks; do not claim host acceptance. Task-specific restrictions take precedence. "
                       else
                         "Only read_file, write_file and edit are authorized; do not invoke shell. " \
                           "No testing or checkpoint command can run inside this worker. Do not claim tests ran. "
                       end
      "\n\n--- ACT RESTRICTED VIBE EXECUTION ENVELOPE ---\n" \
        "The task above retains its authority. Work only inside the disposable working directory. " \
        "Each repository is a directory named by its logical key; access and approved file paths: #{JSON.generate(@scopes.transform_values { |scope| scope.slice('access', 'files', 'new_paths').merge('files' => scope['files'].keys) })}.\n" \
        "Host paths, real checkouts, Git administration, ACTD and live services are not worker roots. " \
        "#{tool_authority}Do not invoke Git administration, network, connectors, skills, delegated agents or background tasks. " \
        "Do not claim refreshed remote refs, live-data compatibility or host acceptance. " \
        "Report missing required inputs and blocked actions, preserving task constraints; never infer real configuration or financial data. " \
        "Modify approved writable paths only. The host generates separate root-relative candidate patches and checks applicability; " \
        "host test, checkpoint, publication, email and other writes remain manual. No retry, fallback, publication or lifecycle mutation by the worker.\n" \
        "--- END ACT RESTRICTED VIBE EXECUTION ENVELOPE ---\n"
    end

    # The socket binds model file and Bash tools to the same confined copy.
    def workspace_arguments
      @shell ? ["--agent-socket", @shell.socket_path] : super
    end

    # Expands the host-owned socket placeholder for exact argv authorization.
    def expand_path_placeholders(value)
      super(value).gsub('${shell_socket}', @shell&.socket_path.to_s)
    end

    # Retains the file-only pilot tool policy unless the native shell is approved.
    def enabled_tools
      @shell_policy ? super + ["bash"] : super
    end

    # Enables only the ordinary POSIX shell; all other exclusions remain.
    def disabled_tools
      @shell_policy ? super - ["bash"] : super
    end

    # Preserves denial of alternate shell and process tool families.
    def denied_shell_tools
      @shell_policy ? super - ["bash"] : super
    end

    # Accepts native Bash calls only for the physically confined attempt.
    def final_response_tools
      @shell_policy ? super + ["file_system.bash"] : super
    end

    # Keeps host instructions authoritative and does not override task restrictions.
    def worker_system_prompt
      return super unless @shell_policy
      "Use only approved file and Bash tools inside the ACT-confined disposable copy. " \
        "Honor task-specific restrictions, read-only repositories and host-owned gates. " \
        "No network, Git administration, MCP, connector, subagent or background actions.\n"
    end

    # Vibe 3.2.9 hides --agent-socket from help. Put it before --version so
    # the CLI must parse it before exiting, without starting a session.
    def version_arguments
      @shell ? ["--agent-socket", File::NULL, "--version"] : super
    end

    # Limits the portable path grammar; explicit byte approval permits tracked
    # instruction files as data, but never credential or Git/config families.
    def safe_input_path!(path, instruction: false)
      unless path.is_a?(String) && path.match?(%r{\A[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*\z}) &&
             path.split("/").none? { |part| %w[. .. .codex config.json].include?(part.downcase) }
        raise VibeLauncher::Error, "unsafe approved repository path"
      end
      return path if instruction && path == "AGENTS.md"
      safe_relative(path)
    end

    # Runs only explicit host Git commands with the qualified minimal environment.
    # Reject nonzero unexpected statuses, stderr, truncation or timeouts.
    def git_result(cwd, *arguments, codes: [0])
      result = @runner.run([@executables.fetch("git").fetch("path"), *arguments], cwd: cwd,
                           env: git_env.merge("GIT_OPTIONAL_LOCKS" => "0"), seconds: 10.0)
      unless codes.include?(result.code) && result.stderr.empty? &&
             !result.timed_out && !result.interrupted && !result.stdout_truncated && !result.stderr_truncated
        raise VibeLauncher::Error, "host Git command refused: #{arguments.first}"
      end
      result
    end

    # Captures actual worktree/parent HEAD, index and status without writes.
    # Selected files must be clean stage-zero tracked regular files and match
    # their explicit approved digests. No ignored/untracked data is copied.
    def read_source_state
      total = 0
      repositories = @entries.to_h do |entry|
        name, path = entry.values_at("name", "path")
        scope = @scopes.fetch(name)
        identity = checkout_identity(path, entry.fetch("remote"))
        unless identity.values_at("head", "remote", "status") == [entry.fetch("base_sha"), entry.fetch("remote_url"), ""]
          raise VibeLauncher::Error, "prepared worktree identity changed: #{name}"
        end
        tracked = git_result(path, "ls-files", "--stage", "-v", "-z").stdout.split("\0").to_h do |row|
          match = /\AH ([0-7]+) [0-9a-f]{40} 0\t(.+)\z/m.match(row)
          raise VibeLauncher::Error, "unsupported tracked entry: #{name}" unless match
          [match[2], match[1]]
        end
        raise VibeLauncher::Error, "tracked paths changed during attempt" unless tracked.keys.sort == @tracked_paths.fetch(name).sort
        files = scope.fetch("files").to_h do |relative, digest|
          mode = tracked[relative]
          absolute = File.join(path, relative)
          stat = File.lstat(absolute)
          unless %w[100644 100755].include?(mode) && stat.file? && !stat.symlink? &&
                 stat.nlink == 1 && File.realpath(absolute) == absolute && Digest::SHA256.file(absolute).hexdigest == digest
            raise VibeLauncher::Error, "approved tracked bytes changed: #{name}/#{relative}"
          end
          total += stat.size
          raise VibeLauncher::Error, "approved input exceeds size bound" if total > INPUT_LIMIT
          [relative, { "sha256" => digest, "mode" => mode == "100755" ? 0o700 : 0o600 }]
        end
        raise VibeLauncher::Error, "worktree changed during inspection" unless checkout_identity(path, entry.fetch("remote")) == identity
        [name, { "identity" => identity, "parent" => checkout_identity(entry.fetch("parent"), entry.fetch("remote")), "files" => files }]
      end
      { "repositories" => repositories }
    end

    # Returns read-only local identity observations including the actual linked
    # worktree index, not the ordinary checkout's index or a remote inference.
    def checkout_identity(path, remote)
      raise VibeLauncher::Error, "noncanonical checkout" unless File.realpath(path) == path
      index = git_result(path, "rev-parse", "--path-format=absolute", "--git-path", "index").stdout.strip
      raise VibeLauncher::Error, "unsafe Git index" unless File.file?(index) && File.realpath(index) == index && !File.symlink?(index)
      digest = Digest::SHA256.file(index).hexdigest
      result = { "head" => git_result(path, "rev-parse", "HEAD").stdout.strip,
                 "remote" => git_result(path, "remote", "get-url", remote).stdout.strip,
                 "status" => git_result(path, "status", "--porcelain=v1", "-z", "--untracked-files=all").stdout,
                 "index" => index, "index_sha256" => digest }
      raise VibeLauncher::Error, "index changed during inspection" unless Digest::SHA256.file(index).hexdigest == digest
      result
    end

    # Copies and rehashes exactly the approved bytes into parallel before/after
    # directories; no repository metadata enters the model-visible directory.
    def copy_source
      @entries.each do |entry|
        name = entry.fetch("name")
        [File.join(@workspace, name), File.join(@evidence_dir, "base", name)].each { |path| FileUtils.mkdir_p(path, mode: 0o700) }
        @source_before.fetch("repositories").fetch(name).fetch("files").each do |relative, file|
          bytes = File.binread(File.join(entry.fetch("path"), relative))
          raise VibeLauncher::Error, "input bytes changed during copy" unless Digest::SHA256.hexdigest(bytes) == file.fetch("sha256")
          [@workspace, File.join(@evidence_dir, "base")].each do |root|
            destination = File.join(root, name, relative)
            FileUtils.mkdir_p(File.dirname(destination), mode: 0o700)
            private_write(destination, bytes)
            File.chmod(file.fetch("mode"), destination)
          end
        end
      end
      @workspace_before = snapshot_tree(@workspace)
      write_json("source-before.json", @source_before)
      write_json("workspace-before.json", @workspace_before)
    end

    # Creates one private regular file exclusively; never overwrites evidence.
    def private_write(path, bytes)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) { |file| file.write(bytes); file.flush; file.fsync }
    end
  end
end
