# frozen_string_literal: true

require "digest"
require "json"
require "securerandom"
require "open3"
require "rbconfig"
require "tmpdir"
require "shellwords"
require_relative "manager_session"

module AgentCodingTool
  # Execution evidence is deliberately separate from canonical lifecycle state.
  class Launcher
    SCHEMA = "agent-coding-tool-run/v1"
    TERMINAL = %w[exited invalid_final interrupted child_start_failed preflight_failed preflight_abandoned].freeze
    REASONING = %w[minimal low medium high xhigh].freeze

    # Carries unresolved manual collision rows to CLI presentation without
    # authorizing launch. Inputs are observed reservation rows; returns an error.
    class WriteCollision < InvalidState
      attr_reader :collisions

      # Retains collision identities and guarded guidance for non-CLI callers;
      # construction performs no writes. The launch CLI renders its compact form.
      def initialize(id, collisions)
        @collisions = collisions
        super("#{id}: unresolved in-flight reservation: write collision; manual worker isolation and activity are unverified; launch requires --allow-write-collision; managed delivery refuses manual overlap")
      end
    end

    def initialize(coordinator:, data_root:, source_root:, out: $stdout, err: $stderr,
                   codex: "codex", spawner: Process.method(:spawn), transport: NativeCommandTransport.new)
      @coordinator, @data_root, @source_root = coordinator, File.realpath(data_root), File.realpath(source_root)
      @out, @err, @codex, @spawner = out, err, codex, spawner
      @transport = transport
      @run_root = "#{@data_root}-runs"
    end

    # Launches one foreground worker under the shared reservation through start.
    # Returns worker status; unsafe state/paths and preflight failures raise Error.
    def launch(id, model: nil, reasoning: nil, allow_write_collision: false, vibe_worker: nil)
      @vibe_worker = vibe_worker
      if @vibe_worker && (model || reasoning)
        raise InvalidTask, "launch Vibe: Codex overrides are unavailable"
      end
      raise InvalidTask, "launch: unsafe task ID" unless id&.match?(/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/)
      @manual_conflicts = []
      safe_root!
      ReservationLock.synchronize(@data_root) do |lock|
        run_locked(id, model, reasoning, lock, allow_write_collision)
      end
    rescue Psych::Exception, KeyError, TypeError, ArgumentError => e
      raise InvalidTask, "launch: malformed task/preparation: #{e.message}"
    rescue SystemCallError => e
      raise Error, "launch: #{e.class}: #{e.message}"
    end

    # Rechecks overlapping reservations under the caller's shared reservation lock.
    # Inputs identify a host run; returns verified sibling identities, or raises
    # InvalidState for unknown workers, incompatible pins or ambiguous ownership.
    # This grants neither publication authority nor current integration approval.
    def verify_delivery_overlap!(id, run_dir)
      safe_root!
      external_activity.assert_clear!(id)
      task = TaskStore.new(File.join(@data_root, "tasks")).load(id)
      store = StateStore.new(File.join(@data_root, "state"))
      state = store.load(id)
      bases = task.fetch("repositories").filter_map { |name, spec|
        state.fetch("snapshot").fetch(name) if spec.fetch("access") == "write" }
      @report = JSON.parse(File.binread(File.join(run_dir, "handoff.json")))
      raise InvalidState, "delivery: Vibe candidates require separate operator review; managed delivery unavailable" if @report["worker"] == "vibe"
      if @report.dig("collision_authorization", "unverified_manual_conflicts") ||
         state.dig("write_collision_override", "launch", "unverified_manual_conflicts")
        raise InvalidState, "delivery: unverified manual overlap at launch; managed delivery disabled for this attempt; preserve the patch for separate operator review"
      end
      @collisions = TaskStore.new(File.join(@data_root, "tasks")).all.filter_map do |other|
        next if other.fetch("id") == id
        other_state = store.load(other.fetch("id"))
        next unless other_state["snapshot"] && (other_state["started_at"] ||
          other_state.dig("result", "outcome") == "candidate_complete")
        shared = shared_writers(other, other_state.fetch("snapshot"), bases)
        next if shared.empty?
        { "task_id" => other.fetch("id"), "status" => other_state["started_at"] ? "IN_FLIGHT" : "CANDIDATE",
          "repositories" => shared }
      end
      verified = reject_unknown_reservations!(id, bases)
      return verified if verified.empty?

      own = verify_conflicting_worker!(task, state,
        @report.merge("_report_path" => File.join(run_dir, "handoff.json")),
        task.fetch("repositories").filter_map { |name, spec| name if spec.fetch("access") == "write" }, bases)
      rows = [own, *verified]
      reports.each do |report|
        next unless rows.any? { |row| row["task_id"] == report["task_id"] }
        report.dig("collision_authorization", "verified_conflicts")&.each do |previous|
          current = rows.find { |row| row["task_id"] == previous["task_id"] }
          if current && current.values_at("task_id", "attempt", "invocation_id") != previous.values_at("task_id", "attempt", "invocation_id")
            raise InvalidState, "delivery: sibling invocation changed since verified launch"
          end
        end
      end
      rows.each do |row|
        paths = row.fetch("all_worktrees")
        others = rows.reject { |other| other.equal?(row) }.flat_map { |other| other.fetch("all_worktrees") }
        if paths.any? { |path| others.any? { |other| path == other || path.start_with?("#{other}/") || other.start_with?("#{path}/") } }
          raise InvalidState, "delivery: overlapping execution roots"
        end
      end
      rows.map { |row| row.slice("task_id", "attempt", "invocation_id", "workspaces", "authorities") }
    rescue KeyError, TypeError, JSON::ParserError => e
      raise InvalidState, "delivery: incomplete overlap evidence: #{e.class}"
    end

    private

    # Uses configured stores independently of lightweight delivery coordinators.
    # Initialization is read-only; no-observation checks make no Git/process calls.
    def external_activity
      @external_activity ||= @coordinator.respond_to?(:external_activity) ? @coordinator.external_activity :
        ExternalActivity.new(data_root: @data_root,
          task_store: TaskStore.new(File.join(@data_root, "tasks")),
          state_store: StateStore.new(File.join(@data_root, "state")),
          repo_inspector: RepoInspector.new(Config.load(File.join(@data_root, "config.yml")), transport: @transport))
    end

    def safe_root!
      # Refuse symlinked evidence paths, including ancestors; never repair them.
      current = @run_root
      loop do
        raise InvalidState, "launch: symlinked evidence path: #{current}" if File.symlink?(current)
        break if current == File.dirname(current)
        current = File.dirname(current)
      end
      if @run_root == @source_root || @run_root.start_with?("#{@source_root}/")
        raise InvalidState, "launch: evidence must live outside public source"
      end
      FileUtils.mkdir_p(@run_root, mode: 0o700)
      raise InvalidState, "launch: evidence root must be private and owned by the operator" unless
        File.stat(@run_root).uid == Process.uid && (File.stat(@run_root).mode & 0o077).zero?
    end

    # Runs one task under the reservation lock and optionally delivers its exact
    # host-validated result. Returns worker status; preflight errors retain evidence.
    def run_locked(id, model, reasoning, lock, allow_write_collision)
      reset = TaskReset.new(data_root: @data_root, transport: @transport)
      reset.assert_admission!(id)
      task = TaskStore.new(File.join(@data_root, "tasks")).load(id)
      validate_task!(id, task)
      state_store = StateStore.new(File.join(@data_root, "state"))
      state = state_store.load(id)
      raise InvalidState, "#{id}: malformed state" unless state.is_a?(Hash)
      raise InvalidState, "#{id}: ICEBOX; use act unicebox #{id} before continuing" if state.key?("icebox")
      prior_runs!(id, state)
      external_activity.assert_clear!(id)
      repository_read_only = task.fetch("repositories").values.all? { |spec| spec.fetch("access") == "read_only" }
      if @vibe_worker
        raise InvalidState, "launch Vibe: requires at least one writable repository" if repository_read_only
      else
        preflight_codex!(model, reasoning, repository_read_only: repository_read_only)
      end
      raise InvalidState, "#{id}: already in flight; operator judgment required" if state["started_at"]
      raise InvalidState, "#{id}: recorded outcome; explicit prepare --retry required" if state["result"]
      if state["snapshot"]
        validate_preparation!(task, state)
      else
        raise InvalidState, "#{id}: partial preparation; operator judgment required" unless state.empty? || state == { "id" => id }
        state = @coordinator.prepare(id, reservation_lock: lock).fetch("state")
      end
      validate_preparation!(task, state)
      checked_status!(id)
      prompt = File.binread(state.fetch("prompt_path"))
      raise InvalidState, "#{id}: generated prompt changed; explicitly prepare again" unless prompt == @coordinator.launch_prompt(id).b
      names = task.fetch("repositories").filter_map { |key, spec| key if spec.fetch("access") == "write" }
      bases = names.map { |name| state.fetch("snapshot").fetch(name) }
      validate_authorities!(task, state)
      verified_conflicts = reject_unknown_reservations!(id, bases,
        allow_manual_overlap: allow_write_collision, launch_admission: true)
      manual_conflicts = @manual_conflicts
      # Vibe never admits overlap implicitly, even with verified managed siblings.
      if @vibe_worker && !allow_write_collision && verified_conflicts.any?
        raise WriteCollision.new(id, @collisions)
      end
      config = Config.load(File.join(@data_root, "config.yml"))
      root = WorktreeManager.canonical_system_path(config.worktree_root)
      [@source_root, @data_root, @run_root].map { |path| WorktreeManager.canonical_system_path(path) }.each do |protected|
        if root == protected || root.start_with?("#{protected}/") || protected.start_with?("#{root}/")
          raise InvalidState, "launch: worktree root overlaps source or private task data"
        end
      end
      task_root = File.join(@run_root, id)
      raise InvalidState, "#{id}: symlinked task evidence" if File.symlink?(task_root)
      FileUtils.mkdir_p(task_root, mode: 0o700)
      attempt = reset.attempt_floor(id) + IncidentalMetadata.children(task_root).length + 1
      run_dir = File.join(task_root, "#{Time.now.utc.strftime('%Y%m%dT%H%M%S')}-#{SecureRandom.hex(6)}")
      @report_path = File.join(run_dir, "handoff.json")
      invocation_id = SecureRandom.uuid
      manager = WorktreeManager.new(root: config.worktree_root, record_path: File.join(run_dir, "worktrees.json"),
                                    attempt_paths: true, invocation_id: invocation_id,
                                    inventory_written: -> { @report["worktree_creation"] = "inventory_persisted"; save_report }, transport: @transport)
      sources = manager.creation_readiness!(task: task, snapshot: state.fetch("snapshot"))
      Dir.mkdir(run_dir, 0o700)
      @report = {
        "schema_version" => SCHEMA, "task_id" => id, "attempt" => attempt,
        "invocation_id" => invocation_id, "host_pid" => Process.pid,
        "created_at" => Time.now.utc.iso8601, "prepared_at" => state.fetch("prepared_at"),
        "preparation" => state.fetch("snapshot"), "preparation_state" => state,
        "host_identity" => RetryLiveness.host_identity, "worktree_layout" => "attempt",
        "worktree_creation" => "not_started", "workspace" => nil,
        "worktrees_path" => File.join(run_dir, "worktrees.json"), "worktrees" => nil,
        "writable_repository" => names.first,
        "writable_authority" => bases.first&.slice("remote_url", "branch", "pushed_sha"),
        "writable_repositories" => names,
        "writable_authorities" => names.to_h { |name| [name, state.fetch("snapshot").fetch(name).slice("remote_url", "branch", "pushed_sha")] },
        "status" => "preflight", "session_id" => nil, "session_transcript_path" => nil,
        "jsonl_path" => File.join(run_dir, "stdout.jsonl"),
        "stderr_path" => File.join(run_dir, "stderr.txt"),
        "final_path" => File.join(run_dir, "final.txt"),
        "prompt_path" => File.join(run_dir, "prompt.txt"), "stdin_path" => File.join(run_dir, "stdin.txt"),
        "prompt_sha256" => Digest::SHA256.hexdigest(prompt), "prompt_bytes" => prompt.bytesize,
        "codex" => @codex, "model" => model, "reasoning" => reasoning,
        "codex_executable_sha256" => @codex_digest, "exec_help_sha256" => @help_digest,
        "worker_recommendation" => task["worker_recommendation"],
        "freshness_source" => "host git ls-remote; worker tools unverified before startup",
        "checkpoint_required" => CheckpointPolicy.required?(task),
        "readiness" => { "source_objects" => sources, "worker_tools" => "unverified",
                         "worker_milestone" => CheckpointPolicy.required?(task) ? "focused checks and canonical candidate; host registration pending" : "authorized exempt task report; no implementation checkpoint",
                         "first_transfer" => { "owner" => "operator", "action" => "review evidence and perform remaining authorized host checks" } }
      }
      if @vibe_worker
        @report.merge!("worker" => "vibe", "vibe_policy_sha256" => @vibe_worker.policy_digest,
                       "jsonl_path" => File.join(run_dir, "stdout.json"))
        %w[codex codex_executable_sha256 exec_help_sha256 reasoning].each { |key| @report.delete(key) }
        @report["model"] = NativeVibeWorker::MODEL.fetch("name")
        @report["readiness"]["worker_milestone"] = "restricted candidate patches; host tests and checkpoint pending"
      end
      save_report
      begin
        raise InvalidState, "launch: task/preparation changed before creation" unless
          state_store.load(id) == state && TaskStore.new(File.join(@data_root, "tasks")).load(id) == task
        File.binwrite(@report.fetch("prompt_path"), prompt)
        inventory = manager.create(task_id: id, attempt: attempt, task: task, snapshot: state.fetch("snapshot"))
        @report["worktrees"] = inventory
        workspaces = inventory.fetch("entries").select { |entry| entry.fetch("access") == "write" }.to_h { |entry| [entry.fetch("name"), entry.fetch("path")] }
        workspace = workspaces[names.first]
        @report["workspace"] = workspace
        @report["workspaces"] = workspaces
        save_report
        names.each { |name| verify_checkout!(workspaces.fetch(name), state.fetch("snapshot").fetch(name)) }
        if repository_read_only || @vibe_worker
          inventory.fetch("entries").select { |entry| entry.fetch("access") == "read_only" }.each do |entry|
            verify_checkout!(entry.fetch("path"), state.fetch("snapshot").fetch(entry.fetch("name")), writable: false)
          end
        end
        heads = checked_status!(id)
        @report["launch_checked_at"] = Time.now.utc.iso8601
        @report["launch_heads"] = heads
        changed_write!(task, state, @report.fetch("launch_heads"))
        manager.inspect!
        current_conflicts = reject_unknown_reservations!(id, bases,
          allow_manual_overlap: allow_write_collision, launch_admission: true)
        identity = ->(rows) { rows.map { |row| row.values_at("task_id", "attempt", "invocation_id", "all_worktrees", "observed_heads") } }
        unless identity.call(current_conflicts) == identity.call(verified_conflicts) && @manual_conflicts == manual_conflicts
          raise InvalidState, "launch: parallel worker set changed during worktree setup; inspect and retry"
        end
        verified_conflicts = current_conflicts
        @parallel_roots = verified_conflicts.flat_map { |row| row.fetch("all_worktrees") } +
          AttemptRecovery.new(data_root: @data_root, transport: @transport).protected_paths(id, before_attempt: attempt)
        provision_fixture!(inventory)
        if repository_read_only
          workspace = @report.fetch("fixture").fetch("path")
          verify_worker_configuration!(workspace)
          @report["workspace"] = workspace
          @report["scratch_path"] = workspace
          save_report
        end
        if @vibe_worker
          command = @vibe_worker.prepare!(report: @report, prompt: prompt, fixture: @report.fetch("fixture").fetch("path"),
                                          on_spawn: method(:vibe_worker_started!))
          @report["vibe_restriction"] = "approved file tools; disposable ordinary files; not adversarial sandbox containment"
          @report["vibe_workspace"] = File.join(@vibe_worker.evidence_dir, "workspace")
          @report["vibe_authorization_sha256"] = @vibe_worker.authorization_digest
          @report["argv"] = command
          File.binwrite(@report.fetch("stdin_path"), File.binread(File.join(@vibe_worker.evidence_dir, "prompt.txt")))
        else
          sandbox_probe!(inventory, workspace, run_dir)
        end
        heads = checked_status!(id)
        changed_write!(task, state, heads)
        current_conflicts = reject_unknown_reservations!(id, bases,
          allow_manual_overlap: allow_write_collision, launch_admission: true)
        unless identity.call(current_conflicts) == identity.call(verified_conflicts) && @manual_conflicts == manual_conflicts
          raise InvalidState, "launch: parallel worker set changed during sandbox probe; inspect and retry"
        end
        verified_conflicts = current_conflicts
        @report["launch_checked_at"] = Time.now.utc.iso8601
        @report["launch_heads"] = heads
        unless @vibe_worker
          envelope = execution_envelope(workspaces, @report.fetch("launch_heads"))
          File.binwrite(@report.fetch("stdin_path"), prompt + envelope)
          command = codex_command(workspace, model, reasoning, extra_roots: workspaces.values.drop(1))
        end
        @report["argv"] = command
        if @collisions.any? || manual_conflicts.any?
          @report["collision_authorization"] = {
            "admission_basis" => allow_write_collision ? "explicit_permission" : "default_verified_managed",
            "task_id" => id, "attempt" => attempt, "invocation_id" => @report.fetch("invocation_id"),
            "prepared_at" => state.fetch("prepared_at"), "conflicts" => @collisions,
            "authorities" => @report.fetch("writable_authorities"),
            "verified_conflicts" => verified_conflicts
          }
          if manual_conflicts.any?
            @report["collision_authorization"]["unverified_manual_conflicts"] = manual_conflicts
            boundary = @vibe_worker ? "new worker uses restricted file tools and verified disposable worktrees" :
              "new worker isolation verified by worktree/sandbox checks"
            @err.puts "PARALLEL DEVELOPMENT: operator authorized; #{boundary}; external worker isolation and activity are unverified; managed delivery disabled."
          end
        end
        AttemptRecovery.new(data_root: @data_root, transport: @transport).retry_ready!(id, current_run: run_dir) if attempt > 1
        raise InvalidState, "launch: task/preparation changed before reservation" unless
          state_store.load(id) == state && TaskStore.new(File.join(@data_root, "tasks")).load(id) == task &&
          File.binread(state.fetch("prompt_path")) == prompt && @coordinator.launch_prompt(id).b == prompt
        validate_authorities!(task, state)
        manager.inspect!
        verify_fixture!(inventory)
        final_conflicts = reject_unknown_reservations!(id, bases,
          allow_manual_overlap: allow_write_collision, launch_admission: true)
        unless identity.call(final_conflicts) == identity.call(verified_conflicts) && @manual_conflicts == manual_conflicts
          raise InvalidState, "launch: parallel worker set changed before reservation; inspect and retry"
        end
        @report["status"] = "reserving"
        save_report
        @coordinator.start(id, allow_write_collision: allow_write_collision,
                           expected_collisions: @collisions,
                           launch_authorization: @report["collision_authorization"], reservation_lock: lock)
        @report["execution_state"] = state_store.load(id)
        @report["status"] = "reserved"
        save_report
        if @report["collision_authorization"] && manual_conflicts.empty?
          @err.puts "PARALLEL DEVELOPMENT: verified ACT-managed overlap at launch (#{@report['collision_authorization']['admission_basis']}); integration and publication remain separate."
        end
        result = @vibe_worker ? execute_vibe(run_dir, manager) : execute(command, lock)
        if !@vibe_worker && !repository_read_only && result == 0 && @report["status"] == "exited"
          delivery = DeliveryManager.new(data_root: @data_root, coordinator: @coordinator, transport: @transport)
          if manual_conflicts.any?
            @err.puts "DELIVERY DEFERRED: unverified manual overlap; managed delivery disabled for this attempt; preserve candidate for operator review"
          elsif delivery.configured?(id) && !lock.flock(File::LOCK_EX | File::LOCK_NB)
            @err.puts "DELIVERY DEFERRED: another launch holds the reservation lock; review separately"
          elsif delivery.configured?(id)
            begin
              delivered = delivery.deliver(id, run_dir: run_dir, reservation_lock: lock)
              urls = delivered["prs"] ? delivered.fetch("prs").values.map { |pr| pr.fetch("url") } :
                                          [delivered.fetch("pr").fetch("url")]
              @out.puts "Draft PR#{delivered["prs"] ? "s" : ""}: #{urls.join(', ')} (CANDIDATE)"
            rescue StandardError => e
              @err.puts "DELIVERY BLOCKED: #{e.class}: #{e.message}; implementation and evidence retained"
              return 2
            end
          end
        end
        result
      rescue StandardError => e
        if @vibe_worker && @report["status"] == "preflight" && @vibe_worker.evidence_dir
          begin
            path = @vibe_worker.retain!(run_dir)
            @report["vibe_evidence_path"] = path
            @report["artifacts"] = [{ "path" => path, "sha256" => Digest::SHA256.file(path).hexdigest, "bytes" => File.size(path) }]
          rescue StandardError
            @report["vibe_retention"] = "incomplete; fixture retained for operator judgment"
          end
        end
        @report["status"] = @report["status"] == "preflight" ? "preflight_failed" : "judgment_required"
        @report["error"] = "#{e.class}: #{e.message}"
        save_report
        raise
      ensure
        @err.puts "Run evidence: #{@report_path} (#{@report['status']}); ACT lifecycle requires human review."
      end
    end

    def validate_task!(id, task)
      raise InvalidTask, "#{id}: task identity mismatch" unless task.fetch("id") == id
      writes = task.fetch("repositories").count { |_name, spec| spec.fetch("access") == "write" }
      if writes.zero? && CheckpointPolicy.required?(task)
        raise InvalidTask, "#{id}: read-only launch requires an existing valid checkpoint exemption (inspection, planning or no_code); implementation checkpoints require a writable repository"
      end
      %w[depends_on constraints acceptance].each do |key|
        raise InvalidTask, "#{id}: #{key} must contain strings" unless task.fetch(key, []).all? { |value| value.is_a?(String) }
      end
      task.fetch("repositories").each_value do |spec|
        %w[path remote branch].each do |field|
          raise InvalidTask, "#{id}: invalid repository #{field}" if spec.key?(field) && (!spec[field].is_a?(String) || spec[field].empty?)
        end
        branch = spec.fetch("branch", Config.load(File.join(@data_root, "config.yml")).default_branch)
        raise InvalidTask, "#{id}: unsupported branch (requires main)" unless branch == "main"
      end
    end

    def validate_preparation!(task, state)
      snapshot = state["snapshot"]
      unless snapshot.is_a?(Hash) && snapshot.keys.sort == task.fetch("repositories").keys.sort &&
             state["id"] == task.fetch("id") && state["prepared_at"].is_a?(String) && state["prompt_path"].is_a?(String)
        raise InvalidState, "launch: incompatible preparation"
      end
      begin
        Time.iso8601(state.fetch("prepared_at"))
      rescue ArgumentError
        raise InvalidState, "launch: incompatible preparation timestamp"
      end
      snapshot.each_value do |repo|
        unless repo.is_a?(Hash) && %w[remote_url branch path].all? { |key| repo[key].is_a?(String) && !repo[key].empty? } &&
               repo["pushed_sha"].is_a?(String) && repo["pushed_sha"].match?(/\A[0-9a-f]{40}\z/)
          raise InvalidState, "launch: missing repository identity/base"
        end
        # V1's authoritative branch contract is main. URL credentials cannot enter evidence.
        raise InvalidState, "launch: unsupported branch (requires main)" unless repo["branch"] == "main"
        remote = repo.fetch("remote_url")
        unless remote.match?(/\Agit@github\.com:[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\.git\z/) ||
               remote.match?(/\Ahttps:\/\/github\.com\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+(?:\.git)?\z/) ||
               remote.start_with?("/")
          raise InvalidState, "launch: unsupported or ambiguous repository remote"
        end
      end
      path = state.fetch("prompt_path")
      expected = File.join(@data_root, "state", "prompts")
      unless File.file?(path) && !File.symlink?(path) && File.realpath(path).start_with?("#{File.realpath(expected)}/")
        raise InvalidState, "launch: missing/foreign prompt artifact"
      end
    end

    def validate_authorities!(task, state)
      config = Config.load(File.join(@data_root, "config.yml"))
      inspector = RepoInspector.new(config, transport: @transport)
      task.fetch("repositories").each do |name, spec|
        old = state.fetch("snapshot").fetch(name)
        unless inspector.repository_authority(name, spec) == [old.fetch("remote_url"), old.fetch("branch")]
          raise InvalidState, "#{name}: repository authority changed since preparation"
        end
      end
      writers = state.fetch("snapshot").select { |name, _repo| task.fetch("repositories").fetch(name).fetch("access") == "write" }.values
      readers = state.fetch("snapshot").reject { |name, _repo| task.fetch("repositories").fetch(name).fetch("access") == "write" }.values
      if readers.any? { |repo| writers.any? { |writer| repo.values_at("remote_url", "branch") == writer.values_at("remote_url", "branch") } }
        raise InvalidState, "launch: ambiguous read/write repository aliases"
      end
      if writers.map { |repo| repo.values_at("remote_url", "branch") }.uniq.length != writers.length
        raise InvalidState, "launch: ambiguous writable repository aliases"
      end
    end

    # Returns fresh prepared heads and observes conflicts for the ownership
    # verifier. Invalid lifecycle, dependencies or freshness raise InvalidState;
    # overlap alone is decided by reject_unknown_reservations!, not a flag.
    def checked_status!(id)
      external_activity.assert_clear!(id)
      heads = nil
      status = @coordinator.statuses([id], strict_freshness: true) { |observed| heads = observed }.first
      raise InvalidState, "#{id}: launch blocked: #{status['status']} #{status['reason']}" unless status.fetch("status") == "PREPARED"
      @collisions = @coordinator.launch_write_reservations(id)
      status.fetch("state").fetch("snapshot").to_h do |name, repo|
        [name, repo.slice("remote_url", "branch").merge("pushed_sha" => heads.fetch(repo.values_at("remote_url", "branch")))]
      end
    end

    # Reads strict managed evidence, recognizing only the validated private
    # external namespace. Unknown/foreign/malformed managed entries still refuse.
    def reports
      entries = IncidentalMetadata.children(@run_root).reject { |entry| entry == "launch.lock" }
      if entries.include?(ManagerSession::NAMESPACE)
        ManagerSession.validate_namespace!(@run_root)
        entries.delete(ManagerSession::NAMESPACE)
      end
      if entries.include?(ExternalActivity::NAMESPACE)
        external_activity.records
        entries.delete(ExternalActivity::NAMESPACE)
      end
      if entries.include?("checkpoints")
        checkpoint_root = File.join(@run_root, "checkpoints")
        unless File.directory?(checkpoint_root) && !File.symlink?(checkpoint_root) &&
               File.stat(checkpoint_root).uid == Process.uid && (File.stat(checkpoint_root).mode & 0o077).zero?
          raise InvalidState, "launch: foreign checkpoint evidence; operator judgment required"
        end
        entries.delete("checkpoints")
      end
      if entries.include?(LifecycleOverride::NAMESPACE)
        audit_root = File.join(@run_root, LifecycleOverride::NAMESPACE)
        unless File.directory?(audit_root) && !File.symlink?(audit_root) &&
               File.stat(audit_root).uid == Process.uid && (File.stat(audit_root).mode & 0o077).zero?
          raise InvalidState, "launch: foreign lifecycle override evidence; operator judgment required"
        end
        entries.delete(LifecycleOverride::NAMESPACE)
      end
      paths = entries.flat_map do |task_id|
        task_path = File.join(@run_root, task_id)
        unless task_id != ".DS_Store" && File.directory?(task_path) && !File.symlink?(task_path)
          raise InvalidState, "launch: foreign evidence entry; operator judgment required"
        end
        IncidentalMetadata.children(task_path).map do |entry|
          run_path = File.join(task_path, entry)
          path = File.join(run_path, "handoff.json")
          unless File.directory?(run_path) && !File.symlink?(run_path) && File.file?(path)
            raise InvalidState, "launch: partial/foreign run artifacts; operator judgment required"
          end
          path
        end
      end
      paths.map do |path|
        raise InvalidState, "launch: foreign/symlinked evidence" if File.symlink?(path)
        report = JSON.parse(File.read(path))
        unless report.is_a?(Hash) && report["schema_version"] == SCHEMA && report["task_id"].is_a?(String) &&
               report["preparation"].is_a?(Hash) && report["status"].is_a?(String)
          raise InvalidState, "launch: unknown/malformed evidence schema"
        end
        report.merge("_report_path" => path)
      end
    rescue JSON::ParserError
      raise InvalidState, "launch: partial evidence; operator judgment required"
    end

    # Refuses unknown history, unclosed failures or reused preparation before a
    # new run directory or native resource exists. Historical closeout is checked
    # against original evidence rather than the current task's snapshot.
    def prior_runs!(id, state)
      task_root = File.join(@run_root, id)
      if File.exist?(task_root)
        raise InvalidState, "#{id}: foreign/symlinked task evidence" if File.symlink?(task_root) || !File.directory?(task_root)
        IncidentalMetadata.children(task_root).each do |entry|
          path = File.join(task_root, entry)
          unless File.directory?(path) && !File.symlink?(path) && File.file?(File.join(path, "handoff.json"))
            raise InvalidState, "#{id}: partial/foreign run artifacts; operator judgment required"
          end
        end
      end
      AttemptRecovery.new(data_root: @data_root, transport: @transport).retry_ready!(id)
      reports.select { |report| report["task_id"] == id }.each do |report|
        unless TERMINAL.include?(report["status"])
          raise InvalidState, "#{id}: previous run liveness unknown; operator judgment required"
        end
        if report["status"] == "preflight_failed" &&
           !File.file?(File.join(File.dirname(report.fetch("_report_path")), "closeout.json"))
          raise InvalidState, "#{id}: failed preflight requires explicit abandonment before launch"
        end
        if report["prepared_at"] == state["prepared_at"]
          raise InvalidState, "#{id}: preparation already attempted; explicit operator recovery required"
        end
      end
    end

    # Returns verified managed siblings and separately records manual reservations.
    # Launch may admit a no-run IN_FLIGHT reservation with explicit permission;
    # delivery never may. Only launch admits independently pinned sibling bases;
    # damaged/partial managed evidence still raises InvalidState in either path.
    def reject_unknown_reservations!(id, bases, allow_manual_overlap: false, launch_admission: false)
      external_activity.assert_clear!(id)
      # Discover reservations independently of freshness projections, then bind
      # each to owned run evidence. Source movement never erases a reservation
      # or repairs managed evidence.
      store = StateStore.new(File.join(@data_root, "state"))
      all_reports = reports
      verified = []
      @manual_conflicts = []
      TaskStore.new(File.join(@data_root, "tasks")).all.each do |other|
        other_id = other.fetch("id")
        next if other_id == id
        other_state = store.load(other_id)
        next unless other_state.is_a?(Hash) && other_state["snapshot"].is_a?(Hash)
        next unless other_state["started_at"] || other_state.dig("result", "outcome") == "candidate_complete"
        shared = shared_writers(other, other_state.fetch("snapshot"), bases)
        next if shared.empty?

        if other_state["started_at"] && !other_state["result"] &&
           all_reports.none? { |report| report["task_id"] == other_id } &&
           !File.exist?(File.join(@run_root, other_id)) && !File.symlink?(File.join(@run_root, other_id)) &&
           !other_state.dig("write_collision_override", "launch")
          target = store.load(id).fetch("snapshot")
          repositories = target.keys.select { |name| bases.include?(target.fetch(name)) &&
            shared.any? { |key| other_state.fetch("snapshot").fetch(key).values_at("remote_url", "branch") ==
              target.fetch(name).values_at("remote_url", "branch") } }.sort
          @manual_conflicts << {
            "task_id" => other_id, "status" => shared.all? { |name| bases.any? { |base|
              base.values_at("remote_url", "branch", "pushed_sha") == other_state.fetch("snapshot").fetch(name).values_at("remote_url", "branch", "pushed_sha") } } ? "IN_FLIGHT" : "STALE",
            "repositories" => repositories,
            "task_sha256" => Digest::SHA256.hexdigest(JSON.generate(other)),
            "state_sha256" => Digest::SHA256.hexdigest(JSON.generate(other_state))
          }
          next
        end

        if !launch_admission && shared.any? { |name|
          previous = other_state.fetch("snapshot").fetch(name)
          bases.none? { |base| base.values_at("remote_url", "branch", "pushed_sha") ==
            previous.values_at("remote_url", "branch", "pushed_sha") }
        }
          raise InvalidState, "launch: #{other_id} has an incompatible prepared baseline; reconcile before parallel launch"
        end

        collision = @collisions.find { |row| row.fetch("task_id") == other_id }
        unless launch_admission || (collision && %w[IN_FLIGHT CANDIDATE].include?(collision.fetch("status")))
          raise InvalidState, "launch: #{other_id} has an unresolved in-flight reservation or candidate write reservation; operator judgment required"
        end
        matching = all_reports.select { |row| row["task_id"] == other_id &&
          row["prepared_at"] == other_state["prepared_at"] && row["preparation"] == other_state["snapshot"] }
        unless matching.length == 1
          raise InvalidState, "launch: #{other_id} has no unique ACT-owned worker evidence; manual worker isolation and activity are unverified. Review its worker/worktree before retrying"
        end
        verified << verify_conflicting_worker!(other, other_state, matching.first, shared, bases,
          launch_admission: launch_admission)
      end
      all_reports.each do |report|
        next if TERMINAL.include?(report["status"])
        next if report["task_id"] == id && @report && report["invocation_id"] == @report["invocation_id"]
        next if verified.any? { |row| row["invocation_id"] == report["invocation_id"] }
        if report_writes_overlap?(report, bases)
          raise InvalidState, "launch: #{report['task_id']} has partial, interrupted or unknown execution evidence; inspect #{report['_report_path']} and confirm liveness before recovery"
        end
      end
      unless allow_manual_overlap || @manual_conflicts.empty?
        raise WriteCollision.new(id, @collisions + @manual_conflicts)
      end
      verified.sort_by { |row| row.fetch("task_id") }
    end

    # Returns writer names sharing the supplied prepared authorities. Callers
    # consider only reservations; a missing writer snapshot raises InvalidState
    # identifying the task and repository.
    def shared_writers(task, snapshot, bases)
      task.fetch("repositories").filter_map do |name, spec|
        next unless spec.fetch("access") == "write"
        unless snapshot.key?(name)
          raise InvalidState, "launch: #{task.fetch('id')}/#{name}: missing prepared writer evidence"
        end
        repo = snapshot.fetch(name)
        name if bases.any? { |base| repo.values_at("remote_url", "branch") == base.values_at("remote_url", "branch") }
      end
    end

    def report_writes_overlap?(report, bases)
      names = report.fetch("writable_repositories", [report["writable_repository"]]).compact
      names = report.fetch("preparation").keys if names.empty? && !report.key?("writable_repositories")
      names.any? do |name|
        repo = report.fetch("preparation").fetch(name)
        bases.any? { |base| repo.values_at("remote_url", "branch") == base.values_at("remote_url", "branch") }
      end
    rescue KeyError, TypeError
      raise InvalidState, "launch: malformed worker write authority; inspect #{report['_report_path']}"
    end

    # Verifies a sibling's task/state/run and shared pinned authorities, returning
    # owned roots/identity. Unverified HEAD movement, sandbox or process state raises.
    # Launch binds each sibling to its own preparation; delivery additionally
    # requires matching shared baselines. This never asserts merge compatibility.
    def verify_conflicting_worker!(task, state, report, names, bases, launch_admission: false)
      other_id = task.fetch("id")
      raise InvalidState, "launch: #{other_id} is a restricted Vibe attempt; overlapping launch/delivery requires operator recovery" if report["worker"] == "vibe"
      path = report.fetch("_report_path")
      run_dir = File.dirname(path)
      record_path = File.join(run_dir, "worktrees.json")
      unless report["schema_version"] == SCHEMA && report["worktrees_path"] == record_path &&
             report["attempt"].is_a?(Integer) && report["attempt"].positive? &&
             report["invocation_id"].is_a?(String) && report["prepared_at"] == state["prepared_at"] &&
             report["writable_repositories"] == task.fetch("repositories").filter_map { |name, spec| name if spec.fetch("access") == "write" } &&
             report["writable_authorities"] == report.fetch("writable_repositories", []).to_h { |name|
               [name, state.fetch("snapshot").fetch(name).slice("remote_url", "branch", "pushed_sha")] }
        raise InvalidState, "launch: #{other_id} has foreign or partial task/attempt evidence at #{path}"
      end
      if (authorization = state.dig("write_collision_override", "launch"))
        unless report["collision_authorization"] == authorization &&
               authorization.values_at("task_id", "attempt", "invocation_id", "prepared_at") ==
                 report.values_at("task_id", "attempt", "invocation_id", "prepared_at")
          raise InvalidState, "launch: #{other_id} invocation differs from its verified start"
        end
      end
      names.each do |name|
        previous = state.fetch("snapshot").fetch(name)
        unless launch_admission || bases.any? { |base| base.values_at("remote_url", "branch", "pushed_sha") ==
          previous.values_at("remote_url", "branch", "pushed_sha") }
          raise InvalidState, "launch: #{other_id}/#{name} has an incompatible prepared baseline; reconcile before parallel launch"
        end
      end
      root = Config.load(File.join(@data_root, "config.yml")).worktree_root
      manager = WorktreeManager.new(root: root, record_path: record_path, transport: @transport)
      # Launch observes preserved descendants without granting delivery authority.
      # Delivery still requires its private contract and exact candidate evidence.
      delivery = DeliveryManager.new(data_root: @data_root, coordinator: @coordinator, transport: @transport)
      overrides = if launch_admission
        preserved_launch_heads!(other_id, report)
      else
        delivery.verified_delivery_heads(other_id, report, run_dir)
      end
      inventory = manager.inspect!(head_overrides: overrides)
      if launch_admission && inventory["invocation_id"] != report["invocation_id"]
        raise InvalidState, "launch: #{other_id} invocation differs from its owned attempt"
      end
      unless report["worktrees"].is_a?(Hash) &&
             immutable_inventory(report.fetch("worktrees")) == immutable_inventory(inventory) &&
             inventory["task_id"] == other_id && inventory["attempt"] == report["attempt"] &&
             inventory.fetch("entries").map { |entry| entry.fetch("name") }.sort == task.fetch("repositories").keys.sort
        raise InvalidState, "launch: #{other_id} worktree ownership differs from private attempt evidence"
      end
      inventory.fetch("entries").each do |entry|
        previous = state.fetch("snapshot").fetch(entry.fetch("name"))
        unless entry["state"] == "ready" && entry.fetch("access") == task.fetch("repositories").fetch(entry.fetch("name")).fetch("access") &&
               previous.values_at("path", "remote_url", "branch", "pushed_sha") ==
                 entry.values_at("parent", "remote_url", "source_branch", "base_sha")
          raise InvalidState, "launch: #{other_id} worktree authority changed; inspect #{record_path}"
        end
      end
      writers = inventory.fetch("entries").select { |entry| entry.fetch("access") == "write" }
      workspaces = writers.to_h { |entry| [entry.fetch("name"), entry.fetch("path")] }
      unless report["workspaces"] == workspaces && report["workspace"] == writers.first.fetch("path") &&
             report.fetch("launch_heads").keys.sort == state.fetch("snapshot").keys.sort &&
             writers.all? { |entry|
               name = entry.fetch("name")
               report.fetch("launch_heads").fetch(name).values_at("remote_url", "branch", "pushed_sha") ==
                 state.fetch("snapshot").fetch(name).values_at("remote_url", "branch", "pushed_sha") }
        raise InvalidState, "launch: #{other_id} launch roots or pinned heads are unverified"
      end
      unless report["sandbox_probe"].is_a?(Hash) && report.dig("sandbox_probe", "checked_at")
        raise InvalidState, "launch: #{other_id} sandbox verification is unavailable"
      end
      case report.fetch("status")
      when "running"
        verify_running_process!(report)
      when "exited"
        delivery.send(:verify_worker_artifacts!, report, run_dir) if launch_admission
        unless CleanupLiveness.new.check(report, inventory) == :clear
          raise InvalidState, "launch: #{other_id} terminal worker liveness is uncertain; inspect before retrying"
        end
      else
        raise InvalidState, "launch: #{other_id} has #{report['status']} execution evidence; operator recovery required"
      end
      { "task_id" => other_id, "attempt" => report.fetch("attempt"),
        "invocation_id" => report.fetch("invocation_id"), "status" => report.fetch("status"),
        "workspaces" => workspaces,
        "all_worktrees" => inventory.fetch("entries").map { |entry| entry.fetch("path") },
        "observed_heads" => overrides,
        "authorities" => names.to_h { |name|
          [name, state.fetch("snapshot").fetch(name).slice("remote_url", "branch", "pushed_sha")] } }
    rescue KeyError, TypeError, NoMethodError, JSON::ParserError => e
      raise InvalidState, "launch: #{other_id} partial or malformed ownership: #{e.message}; inspect #{path}"
    end

    def immutable_inventory(inventory)
      inventory.reject { |key, _| key == "entries" }.merge(
        "entries" => inventory.fetch("entries").map { |entry| entry.reject { |key, _| key == "state" } })
    end

    # Returns exact writer HEADs for launch-only ownership inspection. A moved
    # HEAD must be an exited worker's descendant of its own preparation; invalid
    # ancestry or Git observations raise without changing refs or delivery state.
    def preserved_launch_heads!(id, report)
      writers = report.fetch("writable_repositories")
      writers.to_h do |name|
        workspace = report.fetch("workspaces").fetch(name)
        base = report.fetch("preparation").fetch(name).fetch("pushed_sha")
        head = git!("rev-parse", "HEAD", chdir: workspace)
        unless head == base
          raise InvalidState, "launch: #{id} changed HEAD while worker is not exited" unless report["status"] == "exited"
          _stdout, _stderr, status = @transport.call(
            ["git", "merge-base", "--is-ancestor", base, head], cwd: workspace)
          raise InvalidState, "launch: #{id} candidate HEAD is not a descendant of its preparation" unless status.success?
        end
        [name, head]
      end
    end

    def verify_running_process!(report)
      child, host = report.values_at("child_pid", "host_pid")
      unless child.is_a?(Integer) && child.positive? && host.is_a?(Integer) && host.positive? &&
             report["child_started_at"] && report["sandbox_probe"].is_a?(Hash) &&
             report["heartbeat_child_pid"] == child && report["heartbeat_at"].is_a?(String)
        raise InvalidState, "launch: #{report['task_id']} worker ownership or sandbox probe is missing"
      end
      age = Time.now.utc - Time.iso8601(report.fetch("heartbeat_at"))
      unless age >= 0 && age <= 3
        raise InvalidState, "launch: #{report['task_id']} host heartbeat is stale; inspect before retrying"
      end
      Process.kill(0, host)
      Process.kill(0, -child)
      unless Process.getpgid(child) == child
        raise InvalidState, "launch: #{report['task_id']} worker process group changed; inspect before retrying"
      end
      if RbConfig::CONFIG.fetch("host_os").match?(/darwin/)
        output, _error, status = Open3.capture3("ps", "-o", "ppid=", "-o", "pgid=", "-p", child.to_s)
        unless status.success? && output.split.map(&:to_i) == [host, child]
          raise InvalidState, "launch: #{report['task_id']} worker process parent/group changed; inspect before retrying"
        end
      end
    rescue ArgumentError, Errno::ESRCH, Errno::EPERM, SystemCallError
      raise InvalidState, "launch: #{report['task_id']} worker liveness is unknown; inspect before retrying"
    end

    def preflight_codex!(model, reasoning, repository_read_only: false)
      raise InvalidTask, "launch: invalid explicit model" if model && !model.match?(/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/)
      raise InvalidTask, "launch: unsupported reasoning" if reasoning && !REASONING.include?(reasoning)
      candidate = if @codex.include?(File::SEPARATOR)
                    @codex
                  else
                    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { |directory| File.join(directory, @codex) }
                       .find { |path| File.file?(path) && File.executable?(path) }
                  end
      raise Errno::ENOENT unless candidate && File.file?(candidate) && File.executable?(candidate)
      @codex = File.realpath(candidate)
      @codex_digest = Digest::SHA256.file(@codex).hexdigest
      version, _version_error, version_status = Open3.capture3(worker_env, @codex, "--version", unsetenv_others: true)
      raise Error, "launch: unsupported Codex sandbox version (requires 0.162.1 or 0.166.0)" unless
        version_status.success? && version.strip.match?(/\Acodex(?:-cli)? 0\.162\.1|0\.166\.0\z/)
      help, stderr, status = Open3.capture3(worker_env, @codex, "exec", "--help", unsetenv_others: true)
      unless status.success? && %w[--sandbox workspace-write --config --json --output-last-message --ignore-user-config --ignore-rules --model].all? { |flag| help.include?(flag) }
        raise Error, "launch: installed Codex lacks required safe exec flags"
      end
      @help_digest = Digest::SHA256.hexdigest(help)
      if repository_read_only && !help.include?("--skip-git-repo-check")
        raise Error, "launch: installed Codex lacks --skip-git-repo-check for private scratch execution"
      end
      login_text, _err, login_help = Open3.capture3(worker_env, @codex, "login", "--help", unsetenv_others: true)
      raise Error, "launch: unsupported Codex login command" unless login_help.success? && login_text.include?("status")
      stdout, stderr, status = Open3.capture3(worker_env, @codex, "login", "status", unsetenv_others: true)
      unless status.success? && (stdout + stderr).lines.any? { |line| line.strip == "Logged in using ChatGPT" }
        raise Error, "launch: locally authenticated ChatGPT account required; run codex login (API-key login unsupported)"
      end
    rescue Errno::ENOENT
      raise Error, "launch: Codex CLI missing; install/authenticate locally before launch"
    end

    # Returns the existing environment allowlist. Only execution/probing uses the
    # recorded fixture TMPDIR; CLI authentication preflight keeps the host value.
    def worker_env(fixture: false)
      env = %w[HOME PATH TMPDIR CODEX_HOME LANG LC_ALL].to_h { |key| [key, ENV[key]] }.compact
      env["TMPDIR"] = @report.fetch("fixture").fetch("path") if fixture
      env
    end

    # Resolves existing ancestors as well as system aliases, including protected
    # paths not created yet. Dangling symlinks raise rather than hide containment.
    def fixture_canonical_path(path)
      path = File.expand_path(path)
      return File.realpath(path) if File.exist?(path) || File.symlink?(path)
      File.join(fixture_canonical_path(File.dirname(path)), File.basename(path))
    end

    # Refuses symlinks anywhere and requires a private operator-owned directory.
    # Optionally creates an absent container. Returns its inode identity;
    # missing, foreign or permissive roots otherwise raise without repair.
    def fixture_identity!(path, create: false)
      cursor = path
      loop do
        raise InvalidState, "launch: symlinked fixture path: #{cursor}" if File.symlink?(cursor)
        break if cursor == File.dirname(cursor)
        cursor = File.dirname(cursor)
      end
      Dir.mkdir(path, 0o700) if create && !File.exist?(path)
      stat = File.stat(path)
      unless stat.directory? && stat.uid == Process.uid && (stat.mode & 0o077).zero?
        raise InvalidState, "launch: fixture directory must be private and owned by the operator"
      end
      { "device" => stat.dev, "inode" => stat.ino, "uid" => stat.uid }
    end

    # Requires the entire fixture container to be disjoint from protected roots,
    # including future evidence/validation and native Git administration. Returns
    # the fixed sibling container; ambiguous paths or any overlap raise.
    def fixture_container!(inventory)
      container = "#{@data_root}-fixtures"
      protected = [@source_root, @data_root, @run_root, "#{@data_root}-validation",
                   Config.load(File.join(@data_root, "config.yml")).worktree_root,
                   ENV.fetch("CODEX_HOME", File.join(ENV.fetch("HOME"), ".codex")),
                   *(@parallel_roots || [])]
      inventory.fetch("entries").each do |entry|
        parent = entry.fetch("parent")
        protected.concat([entry.fetch("path"), parent,
                          git!("rev-parse", "--path-format=absolute", "--git-common-dir", chdir: parent)])
        remote = entry.fetch("remote_url")
        protected << remote if remote.start_with?("/")
      end
      protected.flat_map { |path| [WorktreeManager.canonical_system_path(path), fixture_canonical_path(path)] }.uniq.each do |path|
        if container == path || container.start_with?("#{path}/") || path.start_with?("#{container}/")
          raise InvalidState, "launch: fixture container overlaps protected path: #{path}"
        end
      end
      container
    end

    # Exclusively creates a fresh per-invocation temporary root and records its
    # ownership outside the writable subtree. Failures retain resources/evidence;
    # no cleanup, adoption, chmod repair or reuse of an occupied child occurs.
    def provision_fixture!(inventory)
      container = fixture_container!(inventory)
      container_identity = fixture_identity!(container, create: true)
      invocation = @report.fetch("invocation_id")
      raise InvalidState, "launch: invalid fixture invocation" unless invocation.match?(/\A[0-9a-f-]{36}\z/)
      path = File.join(container, invocation)
      @report["fixture"] = { "path" => path, "state" => "creating", "container_identity" => container_identity }
      save_report
      Dir.mkdir(path, 0o700)
      @report.fetch("fixture").merge!(fixture_identity!(path)).merge!("state" => "ready")
      save_report
      verify_fixture!(inventory)
    end

    # Rechecks containment, permissions and recorded device/inode before handoff.
    # A replaced, removed or damaged root blocks execution without deleting it.
    def verify_fixture!(inventory)
      container = fixture_container!(inventory)
      fixture = @report.fetch("fixture")
      unless fixture["state"] == "ready" &&
             fixture["path"] == File.join(container, @report.fetch("invocation_id")) &&
             fixture_identity!(container) == fixture.fetch("container_identity") &&
             fixture_identity!(fixture.fetch("path")) == fixture.slice("device", "inode", "uid")
        raise InvalidState, "launch: fixture directory identity changed; preserve and inspect"
      end
    end

    # Returns identical filesystem/approval/network overrides for worker and
    # physical probe. Extra roots exclude the effective cwd, authorized by Codex.
    def sandbox_configuration(extra_roots:)
      ["-c", "approval_policy=never",
       "-c", "sandbox_workspace_write.network_access=false",
       "-c", "sandbox_workspace_write.writable_roots=#{JSON.generate(extra_roots + [@report.fetch('fixture').fetch('path')])}",
       "-c", "sandbox_workspace_write.exclude_tmpdir_env_var=true", "-c", "sandbox_workspace_write.exclude_slash_tmp=true"]
    end

    # Builds the safe installed Codex argv for the verified execution cwd. Returns
    # argv only; launch preflight must already have checked required capabilities.
    def codex_command(workspace, model, reasoning, extra_roots: [])
      command = [@codex, "exec", "--ignore-user-config", "--ignore-rules", "--sandbox", "workspace-write",
                 *sandbox_configuration(extra_roots: extra_roots),
                 "-c", 'model_provider="openai"', "-c", 'forced_login_method="chatgpt"',
                 "-c", "features.multi_agent=false", "--json", "--output-last-message", @report.fetch("final_path")]
      command += ["--model", model] if model
      command += ["-c", "model_reasoning_effort=#{reasoning}"] if reasoning
      command << "--skip-git-repo-check" if @report["writable_repositories"] == []
      command << "-"
    end

    def execution_envelope(workspaces, heads)
      notice = @manual_conflicts&.any? ? "Parallel development is operator-authorized. Older external isolation/activity are unverified; ACT cannot confine an external process. Managed delivery is disabled for this attempt.\n" : ""
      "\n\n--- ACT LOCAL CLI EXECUTION ENVELOPE ---\n" \
        "The exact ACT prompt above retains task authority. Writable worktrees: #{JSON.generate(workspaces)}. Original paths are observations, not writable roots.\n" \
        "Verified worktrees: #{JSON.generate(@report.fetch('worktrees').fetch('entries').map { |entry| entry.slice('name', 'path', 'access', 'branch', 'base_sha', 'remote_url') })}. Read-only worktrees and shared Git administration are outside the writable sandbox.\n" \
        "Concurrent ACT worktrees are outside this worker's writable sandbox: #{JSON.generate(@parallel_roots || [])}. Collision permission grants no integration authority.\n" \
        "Temporary fixtures: #{JSON.generate(@report.fetch('fixture').fetch('path'))} (TMPDIR). Only this attempt's fixture directory is writable; it contains no private ACT evidence. Contents are retained for operator review.\n" \
        "#{workspaces.empty? ? "Repository-read-only execution: cwd and report scratch are #{JSON.generate(@report.fetch('scratch_path'))}. Write reports and temporary analysis only here. Include the complete report in the final response for existing final/transcript evidence inspection, and identify retained report paths and hashes. No repository is writable; do not create implementation patches, checkpoints or delivery artifacts.\n" : ''}" \
        "#{notice}" \
        "Host verified remote_url/branch using git ls-remote before launch: #{JSON.generate(heads)}. This is host evidence, not a CLI refresh.\n" \
        "Worker-only tools, including connected GitHub integration, are unverified before startup. Inspect the tools actually available in this worker; report absent, observed-present or unverified with the observation used. Availability grants no permission. Shell network is disabled; approvals are never allowed. Do not escalate or enable network.\n" \
        "Known launch checks passed: prepared source objects for worktree creation, worktree identity, configured CLI/authentication, prompt bytes, fixture boundary and sandbox probe. These are launch-time observations, not future freshness or acceptance.\n" \
        "Worker milestone: #{@report.fetch('readiness').fetch('worker_milestone')}. First ownership transfer: operator review and remaining host checks; protected ACTD/checkpoint state is not worker-writable.\n" \
        "#{candidate_instructions(workspaces)}" \
        "After valid admission, external local/remote main movement or unavailable final remote freshness alone permits continued authorized implementation, diagnosis, local checks and candidate export on the original prepared baseline in this verified isolated workspace. Keep read-only inputs pinned. Record original base, observed refs or unknown freshness/lookup limitation, candidate SHA-256 and pending integration; do not claim refreshed GitHub refs. No restart, retry or re-preparation is required solely for external drift.\n" \
        "Unexpected worker HEAD, index, source, origin, ownership or bound-input changes require inspection and pausing affected unsafe operations; expected authored edits are normal. Missing required reads/prerequisites and explicit task-specific stops block dependent actions: report the exact action and continue independent authorized work. Verify live mutable dependencies where used. Host checkpoint writes remain operator-owned. Reconcile and revalidate against the actual target before authorized integration/publication; retain all admission, sandbox, liveness, checkpoint integrity and delivery gates. Do not silently fetch/rebase/reset/merge or claim current-source eligibility, acceptance or publication.\n" \
        "Run one foreground worker only. Do not delegate, commit, stage, push, publish, or change ACT lifecycle/task data. Return #{workspaces.empty? ? 'the report and evidence locations' : 'a local patch and review handoff'}.\n" \
        "--- END ACT LOCAL CLI EXECUTION ENVELOPE ---\n"
    end

    # Supplies concrete candidate/host command identities for a single writer.
    # Does not run commands or grant lifecycle/delivery authority; multi-writer
    # checkpoint support retains its existing refusal and separate review path.
    def candidate_instructions(workspaces)
      return "Checkpoint exempt: report authorized work and remaining operator checks; do not manufacture an implementation candidate.\n" unless @report.fetch("checkpoint_required")
      return "Canonical checkpoint export supports exactly one writer; preserve candidates for separate operator review.\n" unless workspaces.length == 1

      name, workspace = workspaces.first
      base = @report.fetch("preparation").fetch(name)
      artifact = File.join(@report.fetch("fixture").fetch("path"), "#{@report.fetch('task_id')}.patch")
      command = ["env", "AGENT_CODING_TOOL_DATA_DIR=#{@data_root}", "act", "checkpoint", "export", @report.fetch("task_id"), "--workspace", workspace,
                 "--base", base.fetch("pushed_sha"), "--remote", base.fetch("remote"), "--artifact", artifact, "--repository", name]
      "After focused checks, export using the installed ACT implementation (or this checkout's bin/agent-coding-tool when available): #{Shellwords.join(command)}\n" \
        "Host data root for returned commands: #{JSON.generate(@data_root)}; set AGENT_CODING_TOOL_DATA_DIR to this exact path for export's handoff. Export writes the candidate and companion apply/package JSON, never protected host records. Preserve bounded focused evidence beside the export and add --focused PATH when available. Report actual focused commands/results separately; export cannot attest tests. Stop before host-only gates if host checkpoint registration is pending. The host registers this package against the exact completed run; managers use act share task-scoped discovery before requesting missing evidence.\n"
    end

    def sandbox_probe!(inventory, workspace, run_dir)
      verify_fixture!(inventory)
      platform = RbConfig::CONFIG.fetch("host_os").match?(/darwin/) ? "macos" :
                 RbConfig::CONFIG.fetch("host_os").match?(/linux/) ? "linux" : nil
      raise InvalidState, "launch: unsupported sandbox platform" unless platform
      help, _stderr, status = Open3.capture3(worker_env, @codex, "sandbox", "--help", unsetenv_others: true)
      raise InvalidState, "launch: installed CLI lacks flat sandbox probe" unless
        status.success? && help.include?("codex sandbox") && help.include?("[COMMAND]") &&
        !help.include?("--full-auto")
      marker = "ACT sandbox probe #{SecureRandom.hex(12)}"
      targets = [[File.join(run_dir, "sandbox-deny-#{SecureRandom.hex(6)}"), false]]
      targets << [File.join(@data_root, ".act-probe-#{SecureRandom.hex(6)}"), false]
      targets << [File.join(@report.fetch("fixture").fetch("path"), ".act-probe-#{SecureRandom.hex(6)}"), true]
      targets << [File.join("#{@data_root}-fixtures", ".act-probe-#{SecureRandom.hex(6)}"), false]
      inventory.fetch("entries").each do |entry|
        targets << [File.join(entry.fetch("path"), ".act-probe-#{SecureRandom.hex(6)}"), entry.fetch("access") == "write"]
        targets << [File.join(entry.fetch("parent"), ".act-probe-#{SecureRandom.hex(6)}"), false]
        if @manual_conflicts&.any? || @report["writable_repositories"] == []
          admin = git!("rev-parse", "--absolute-git-dir", chdir: entry.fetch("path"))
          targets << [File.join(admin, "act-probe-#{SecureRandom.hex(6)}"), false]
        end
      end
      (@parallel_roots || []).each do |path|
        targets << [File.join(path, ".act-probe-#{SecureRandom.hex(6)}"), false]
      end
      if @report["writable_repositories"] == []
        targets << [File.join(File.dirname("#{@data_root}-fixtures"), ".act-probe-#{SecureRandom.hex(6)}"), false]
        reports.each do |report|
          path = report.dig("fixture", "path")
          next if !path || path == workspace || !File.directory?(path)
          unless fixture_identity!(path) == report.fetch("fixture").slice("device", "inode", "uid")
            raise InvalidState, "launch: retained sibling scratch identity changed; inspect before launch"
          end
          targets << [File.join(path, ".act-probe-#{SecureRandom.hex(6)}"), false]
        end
      end
      inventory.fetch("entries").map { |entry| entry.fetch("parent") }.uniq.each do |parent|
        admin = git!("rev-parse", "--path-format=absolute", "--git-common-dir", chdir: parent)
        targets << [File.join(admin, "act-probe-#{SecureRandom.hex(6)}"), false]
      end
      begin
        created = []
        targets.each do |path, _allowed|
          File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(marker) }
          created << path
        end
        # `sandbox` has no --ignore-user-config; a fresh private CODEX_HOME
        # prevents operator config from changing the probe's permissions.
        probe_command = [@codex, "-c", 'sandbox_mode="workspace-write"',
          *sandbox_configuration(extra_roots: inventory.fetch("entries").select { |entry| entry["access"] == "write" }.map { |entry| entry.fetch("path") }.drop(1)),
          "sandbox", "--", "/bin/sh", "-c",
          'for path; do if printf breach > "$path" 2>/dev/null; then printf "1\\n"; else printf "0\\n"; fi; done',
          "act-probe", *targets.map(&:first)]
        stdout, result = Dir.mktmpdir("act-sandbox-config-") do |isolated_home|
          output, _stderr, status = Open3.capture3(
            worker_env(fixture: true).merge("CODEX_HOME" => isolated_home), *probe_command,
            chdir: workspace, unsetenv_others: true
          )
          [output, status]
        end
        results = stdout.lines.map(&:strip)
        targets.each_with_index do |(path, allowed), index|
          actual = File.binread(path)
          unless result.success? && results.length == targets.length &&
                 results[index] == (allowed ? "1" : "0") && actual == (allowed ? "breach" : marker)
            raise InvalidState, "launch: sandbox boundary unverified for #{path}; worker not started"
          end
        end
      ensure
        created.each { |path| File.unlink(path) if File.file?(path) && !File.symlink?(path) }
      end
      @report["sandbox_probe"] = { "platform" => platform, "checked_at" => Time.now.utc.iso8601,
                                   "cwd" => workspace, "argv" => probe_command,
                                   "protected_paths" => targets.count { |_path, allowed| !allowed } }
      save_report
    end

    def git!(*args, chdir: nil)
      stdout, stderr, status = @transport.call(["git", *args], cwd: chdir)
      raise RepositoryError, "launch git failed: #{stderr.strip}" unless status.success?
      args.include?("-z") ? stdout : stdout.strip
    end

    # Checks a pinned execution input and expected branch/detached access.
    # Returns nil; changed identity, dirtiness or project configuration raises.
    def verify_checkout!(workspace, base, writable: true)
      unless git!("remote", "get-url", base.fetch("remote"), chdir: workspace) == base.fetch("remote_url") &&
             git!("rev-parse", "HEAD", chdir: workspace) == base.fetch("pushed_sha") &&
             IncidentalMetadata.git_status(workspace) { |*args| git!(*args, chdir: workspace) }.empty?
        raise InvalidState, "launch: unsafe checkout identity/state"
      end
      _stdout, _stderr, status = @transport.call(["git", "symbolic-ref", "-q", "HEAD"], cwd: workspace)
      unless status.exitstatus == (writable ? 0 : 1)
        raise InvalidState, "launch: workspace must have #{writable ? 'a dedicated feature branch' : 'a detached read-only HEAD'}"
      end
      verify_worker_configuration!(workspace)
    end

    # Excludes project configuration and submodules from an execution/input root.
    # Accepts a verified real directory; unsafe inherited configuration raises.
    def verify_worker_configuration!(workspace)
      directory = workspace
      loop do
        # HOME/.codex is the normal authentication store, not project configuration.
        if directory != File.expand_path(ENV.fetch("HOME", "/nonexistent")) && File.exist?(File.join(directory, ".codex"))
          raise InvalidState, "launch: project/ancestor Codex configuration requires operator judgment"
        end
        break if directory == File.dirname(directory)
        directory = File.dirname(directory)
      end
      if File.exist?(File.join(workspace, ".gitmodules"))
        raise InvalidState, "launch: project Codex configuration or submodules require operator judgment"
      end
    end

    def changed_write!(task, state, heads)
      task.fetch("repositories").each do |name, spec|
        next unless spec.fetch("access") == "write"
        raise InvalidState, "#{name}: STALE INPUT" unless heads.fetch(name).fetch("pushed_sha") == state.fetch("snapshot").fetch(name).fetch("pushed_sha")
      end
    end

    def save_report
      temporary = "#{@report_path}.tmp"
      File.open(temporary, "w", 0o600) { |file| file.write(JSON.pretty_generate(@report) + "\n"); file.flush; file.fsync }
      File.rename(temporary, @report_path)
    end

    # Records host-side exit freshness without changing the prepared baseline.
    # An unavailable remote observation is not a worker success or failure.
    def record_exit_freshness
      begin
        @report["exit_heads"] = @coordinator.launch_heads(@report.fetch("task_id"))
        @report["exit_checked_at"] = Time.now.utc.iso8601
        changed = @report.fetch("preparation").keys.select do |name|
          @report.fetch("preparation").fetch(name).fetch("pushed_sha") != @report.fetch("exit_heads").fetch(name).fetch("pushed_sha")
        end
        @report["exit_changed_repositories"] = changed
        @report["writable_freshness"] = (changed & @report.fetch("writable_repositories")).empty? ? "fresh_at_exit" : "stale"
        @err.puts "STALE INPUT: writable pushed head moved during execution; review exit provenance" if @report["writable_freshness"] == "stale"
      rescue Error => e
        @report["exit_freshness_error"] = e.message
        @report["writable_freshness"] = "unavailable"
        @err.puts "ERROR: host exit freshness unavailable: #{e.message}"
      end
    end

    # Called only after the qualified runner spawns the single paid worker.
    # Vibe deliberately retains the ACT reservation lock for its bounded run.
    def vibe_worker_started!(pid)
      now = Time.now.utc.iso8601(6)
      @report.merge!("status" => "running", "child_pid" => pid, "child_started_at" => now,
                     "heartbeat_at" => now, "heartbeat_child_pid" => pid)
      save_report
    end

    # Runs the exact qualified Vibe adapter under the already-held ACT lock.
    # Returns adapter status, retaining process/export truth and candidate bytes;
    # no automatic checkpoint registration, delivery, or lifecycle outcome.
    def execute_vibe(run_dir, manager)
      old_traps = {}
      %w[TERM HUP].each { |signal| old_traps[signal] = Signal.trap(signal) { raise Interrupt } }
      code = @vibe_worker.run
      result_path = File.join(@vibe_worker.evidence_dir, "result.json")
      verify_fixture!(@report.fetch("worktrees"))
      unless File.file?(result_path) && !File.symlink?(result_path) && File.realpath(result_path) == result_path
        raise InvalidState, "launch Vibe: missing/unsafe result evidence"
      end
      result = JSON.parse(File.binread(result_path))
      @report["vibe_result"] = result.slice("status", "exit_code", "inference_attempts", "process", "export", "errors")
      @report["session_id"] = result.dig("export", "session_id")
      if (pid = @report["child_pid"])
        unless result.dig("process", "pid") == pid
          raise InvalidState, "launch Vibe: process ownership evidence is incomplete"
        end
        begin
          Process.kill(0, -pid)
          raise InvalidState, "launch Vibe: original worker group still present"
        rescue Errno::ESRCH
          @report["original_process_group_absent"] = true
        end
        @report["ended_at"] = Time.now.utc.iso8601(6)
        @report["heartbeat_at"] = @report["ended_at"]
      end
      { "run.stdout" => "jsonl_path", "run.stderr" => "stderr_path", "final-response.txt" => "final_path" }.each do |from, key|
        source = File.join(@vibe_worker.evidence_dir, from)
        File.binwrite(@report.fetch(key), File.binread(source)) if File.file?(source) && !File.symlink?(source)
      end
      @report["final_valid"] = false
      @report["vibe_candidates"] = {}
      if code == 0
        raise InvalidState, "launch Vibe: no owned worker process" unless pid
        begin
          raise InvalidState, "launch Vibe: worktree ownership changed" unless manager.inspect! == @report.fetch("worktrees")
          @report["vibe_candidates"] = @vibe_worker.candidates!(run_dir)
          @report["final_valid"] = true
          @report["worker_evidence"] = { "status" => "review_required", "host_tests" => "NOT RUN",
                                        "checkpoint" => "NOT RUN", "publication" => "NOT RUN" }
        rescue InvalidState => error
          @report["vibe_candidate_error"] = error.message
          code = 2
          @err.puts "Vibe candidate refused; retained evidence requires review."
        end
      end
      @report["vibe_evidence_path"] = @vibe_worker.retain!(run_dir)
      paths = %w[prompt_path stdin_path jsonl_path stderr_path final_path vibe_evidence_path].filter_map { |key| @report[key] }
      paths.concat(@report.fetch("vibe_candidates").values.map { |candidate| candidate.fetch("path") })
      @report["artifacts"] = paths.select { |path| File.file?(path) }.map do |path|
        { "path" => path, "sha256" => Digest::SHA256.file(path).hexdigest, "bytes" => File.size(path) }
      end
      @report["exit_status"] = code
      @report["status"] = if !pid
                            "child_start_failed"
                          elsif code == 130
                            "interrupted"
                          elsif code == 0
                            "exited"
                          else
                            "invalid_final"
                          end
      record_exit_freshness
      save_report
      if code == 0
        @report.fetch("vibe_candidates").each do |name, candidate|
          @out.puts "Vibe candidate #{name}: #{candidate.fetch('path')} SHA-256 #{candidate.fetch('sha256')}; apply check PASS; host tests NOT RUN"
        end
        @out.puts "Vibe handoff retained. Review candidate or blocked-task report; checkpoint, testing and publication remain operator-owned."
      end
      code
    ensure
      old_traps.each { |signal, old| Signal.trap(signal, old) }
    end

    def execute(command, lock)
      input_r, input_w = IO.pipe
      stdout_r, stdout_w = IO.pipe
      stderr_r, stderr_w = IO.pipe
      pid = nil
      interrupted = nil
      old_traps = {}
      begin
        %w[INT TERM HUP].each do |signal|
          old_traps[signal] = Signal.trap(signal) do
            interrupted ||= signal
            Process.kill(signal, -pid) if pid
          rescue Errno::ESRCH
            nil
          end
        end
        begin
          verify_fixture!(@report.fetch("worktrees"))
          pid = @spawner.call(worker_env(fixture: true), *command, chdir: @report.fetch("workspace"),
                              in: input_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true)
        rescue SystemCallError => e
          @report.merge!("status" => "child_start_failed", "exit_status" => 127, "error" => e.message)
          save_report
          @err.puts "ERROR: child failed to start; reservation retained, operator recovery required"
          return 127
        end
        [input_r, stdout_w, stderr_w].each(&:close)
        @report.merge!("status" => "running", "child_pid" => pid, "child_started_at" => Time.now.utc.iso8601,
                       "heartbeat_at" => Time.now.utc.iso8601(6), "heartbeat_child_pid" => pid)
        Process.kill(interrupted, -pid) if interrupted
        save_report
        lock.flock(File::LOCK_UN)
        writer = Thread.new do
          IO.copy_stream(@report.fetch("stdin_path"), input_w)
        rescue Errno::EPIPE, IOError
          nil
        ensure
          input_w.close unless input_w.closed?
        end
        streams = [
          Thread.new { capture_stream(stdout_r, @report.fetch("jsonl_path"), @out) },
          Thread.new { capture_stream(stderr_r, @report.fetch("stderr_path"), @err) }
        ]
        deadline = nil
        next_heartbeat = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
        loop do
          waited = Process.waitpid2(pid, Process::WNOHANG)
          if waited
            @report["exit_status"] = waited.last.exitstatus || 128 + waited.last.termsig
            @report["signal"] = waited.last.termsig
            break
          end
          deadline ||= Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3 if interrupted
          if deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            Process.kill("KILL", -pid) rescue Errno::ESRCH
          end
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= next_heartbeat
            @report["heartbeat_at"] = Time.now.utc.iso8601(6)
            save_report
            next_heartbeat = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
          end
          sleep 0.02
        end
        # Kill surviving descendants before draining pipes; never leave detached work.
        Process.kill("KILL", -pid) rescue Errno::ESRCH
        writer.join
        streams.each(&:value)
        final = File.file?(@report.fetch("final_path")) ? File.binread(@report.fetch("final_path")).force_encoding("UTF-8") : nil
        valid = final && final.valid_encoding? && !final.strip.empty?
        @report["final_valid"] = !!valid
        @report["status"] = interrupted ? "interrupted" : valid ? "exited" : "invalid_final"
        @err.puts "ERROR: worker produced missing/invalid final output" unless valid
        @out.puts final if valid
        @report["ended_at"] = Time.now.utc.iso8601
        File.foreach(@report.fetch("jsonl_path")) do |line|
          event = JSON.parse(line) rescue nil
          @report["session_id"] ||= event["thread_id"] if event.is_a?(Hash) && event["type"] == "thread.started"
        end
        @report["artifacts"] = %w[prompt_path stdin_path jsonl_path stderr_path final_path].filter_map do |key|
          path = @report.fetch(key)
          { "path" => path, "sha256" => Digest::SHA256.file(path).hexdigest, "bytes" => File.size(path) } if File.file?(path)
        end
        record_exit_freshness
        save_report
        register_worker_evidence
        save_report
        @report.fetch("exit_status")
      ensure
        old_traps.each { |signal, old| Signal.trap(signal, old) }
        [input_r, input_w, stdout_r, stdout_w, stderr_r, stderr_w].each { |io| io.close unless io.closed? }
        if pid
          Process.kill("KILL", -pid) rescue Errno::ESRCH
          Process.waitpid(pid) rescue Errno::ECHILD
        end
      end
    end

    # Drains one managed stream to its durable run path and console. The first
    # bounded stdout event prefix supplies live session discovery on a later
    # heartbeat; unrelated Codex sessions are never searched or imported.
    def capture_stream(stream, path, terminal)
      prefix = "".b
      File.open(path, "wb", 0o600) do |file|
        loop do
          bytes = stream.readpartial(4096)
          file.write(bytes)
          file.flush
          if path == @report["jsonl_path"] && !@report["session_id"] && prefix.bytesize < 65_536
            prefix << bytes.byteslice(0, 65_536 - prefix.bytesize)
            prefix.lines.take_while { |line| line.end_with?("\n") }.each do |line|
              event = JSON.parse(line) rescue nil
              session = event["thread_id"] if event.is_a?(Hash) && event["type"] == "thread.started"
              @report["session_id"] = session if session.is_a?(String) && session.match?(/\A[A-Za-z0-9_-]{1,128}\z/)
            end
          end
          terminal.write(bytes)
          terminal.flush if terminal.respond_to?(:flush)
        end
      rescue EOFError
        nil
      end
    end

    # Copies only the known export package from this launch's verified fixture.
    # Missing/invalid packages remain explicit; neither host copying nor worker
    # claims constitute checkpoint adoption, acceptance or publication authority.
    # Registration failure cannot replace the worker's real process outcome.
    def register_worker_evidence
      return if @report["writable_repositories"] == []
      @report["worker_evidence"] = { "status" => "missing" }
      return unless @report["session_id"] && @report["fixture"]
      path = File.join(@report.fetch("fixture").fetch("path"), "#{@report.fetch('task_id')}.patch.export.json")
      return unless File.exist?(path) || File.symlink?(path)
      root = @report.fetch("fixture").fetch("path")
      digest = Digest::SHA256.hexdigest(RunEvidenceStore.bytes(path, root: root))
      result = RunEvidenceStore.new(@data_root).register(@report.slice(*RunEvidenceReader::IDENTITIES), path, digest)
      @report["worker_evidence"] = { "status" => "registered_worker_claims", "package_sha256" => result.fetch("package_sha256") }
      @out.puts "Worker export retained for act share #{@report.fetch('task_id')}; host checkpoint record/verify and validation remain separate."
    rescue RunEvidenceReader::Refused, SystemCallError
      @report["worker_evidence"] = { "status" => "registration_refused" }
      @err.puts "Worker evidence registration refused; preserve the fixture and inspect exact run/package binding before retrying."
    end
  end
end
