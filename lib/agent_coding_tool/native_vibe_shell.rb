# frozen_string_literal: true

require "securerandom"

module AgentCodingTool
  # Owns one private protocol-v2 broker and its bound Seatbelt configuration.
  # The Vibe process retains the provider credential; the broker never receives it.
  class NativeVibeShell
    BROKER = File.expand_path("native_vibe_shell.py", __dir__)
    SANDBOX = "/usr/bin/sandbox-exec"

    attr_reader :socket_path, :inputs

    # Checks explicit standing runtime identities without starting a process.
    def self.verify_policy!(policy, runtime_files)
      VibeLauncher::Validate.fields(policy, %w[python python_sha256 sandbox_exec_sha256], "Vibe shell policy")
      python = VibeLauncher::Validate.string(policy.fetch("python"), "Vibe shell Python")
      prefix = File.dirname(File.dirname(python))
      unless python.start_with?("/") && File.expand_path(python) == python &&
             runtime_files.keys.all? { |path| path.start_with?("#{prefix}/lib/") }
        raise VibeLauncher::Error, "Vibe shell Python is outside the pinned Vibe environment"
      end
      { python => policy.fetch("python_sha256"), SANDBOX => policy.fetch("sandbox_exec_sha256") }.each do |path, digest|
        VibeLauncher::Validate.digest(digest, "Vibe shell executable SHA-256")
        unless File.file?(path) && File.executable?(path) && Digest::SHA256.file(path).hexdigest == digest
          raise VibeLauncher::Error, "Vibe shell executable identity changed"
        end
      end
    end

    # Binds a nonsecret host configuration; the socket path is short enough for macOS.
    def initialize(policy:, workspace:, writers:, evidence_dir:, runner:, env:, transport_parent: "/private/tmp")
      @python = policy.fetch("python")
      @runner = runner
      @env = env
      @workspace = workspace
      @transport = File.join(transport_parent, "act-vibe-#{SecureRandom.hex(12)}")
      @socket_path = File.join(@transport, "rpc.sock")
      @ready = File.join(@transport, "ready")
      @home = File.join(@transport, "home")
      @tmp = File.join(@transport, "tmp")
      @config = File.join(evidence_dir, "shell-config.json")
      @profile = File.join(evidence_dir, "shell-profile.sb")
      @stderr = File.join(evidence_dir, "shell-broker.stderr")
      @report = File.join(evidence_dir, "shell-broker.json")
      @inputs = [@config, @profile]
      config = { "workspace" => workspace, "writers" => writers, "home" => @home, "tmp" => @tmp,
                 "socket" => @socket_path, "ready" => @ready, "profile" => @profile, "report" => @report }
      write_private(@config, JSON.generate(config) + "\n")
      @broker_digest = Digest::SHA256.file(BROKER).hexdigest
      result = @runner.run([@python, "-I", BROKER, "profile", @config], cwd: workspace,
                           env: @env, seconds: 10.0)
      unless result.code == 0 && result.stderr.empty? && !result.stdout.empty? &&
             !result.timed_out && !result.interrupted && !result.stdout_truncated && !result.stderr_truncated
        raise VibeLauncher::Error, "Vibe Seatbelt profile preparation failed"
      end
      write_private(@profile, result.stdout)
      raise VibeLauncher::Error, "Vibe shell broker changed during preparation" unless Digest::SHA256.file(BROKER).hexdigest == @broker_digest
    end

    # Returns exact prepared profile and broker identities for the authorization record.
    def authorization
      { "broker_sha256" => @broker_digest, "profile_sha256" => Digest::SHA256.file(@profile).hexdigest,
        "config_sha256" => Digest::SHA256.file(@config).hexdigest }
    end

    # Starts a credential-free child, waiting only for its local readiness marker.
    def start
      unless Digest::SHA256.file(BROKER).hexdigest == @broker_digest
        raise VibeLauncher::Error, "Vibe shell broker changed after preparation"
      end
      Dir.mkdir(@transport, 0o700)
      @owns_transport = true
      [@home, @tmp].each { |path| Dir.mkdir(path, 0o700) }
      read_end, @parent_liveness = IO.pipe
      File.open(@stderr, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |log|
        @pid = Process.spawn(@env.merge("HOME" => @home, "TMPDIR" => @tmp),
                             @python, "-I", BROKER, "serve", @config, chdir: @workspace,
                             unsetenv_others: true, in: read_end, out: File::NULL, err: log,
                             pgroup: true, close_others: true)
      end
      read_end.close
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      loop do
        if Process.waitpid(@pid, Process::WNOHANG)
          @pid = nil
          raise VibeLauncher::Error, "Vibe shell broker exited before readiness"
        end
        return if File.file?(@ready) && File.socket?(@socket_path)
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          raise VibeLauncher::Error, "Vibe shell broker readiness failed"
        end
        sleep(0.025)
      end
    ensure
      read_end&.close unless read_end&.closed?
    end

    # Stops the owned broker before evidence finalization; no shell fallback.
    def stop
      @parent_liveness&.close unless @parent_liveness&.closed?
      if @pid
        begin
          status = Timeout.timeout(10) { Process.waitpid2(@pid).last }
          raise VibeLauncher::Error, "Vibe shell broker did not stop cleanly" unless status.success?
        rescue Timeout::Error
          begin
            Process.kill("KILL", @pid)
          rescue Errno::ESRCH
            nil
          end
          Process.waitpid(@pid)
          raise VibeLauncher::Error, "Vibe shell broker shutdown failed"
        ensure
          @pid = nil
        end
      end
    ensure
      FileUtils.remove_entry_secure(@transport) if @owns_transport
      @owns_transport = false
    end

    # A successful candidate needs actual bound Vibe communication and clean shutdown.
    def verify_completed!
      report = JSON.parse(File.binread(@report))
      unless report["initialized"] == true && report["executions"].is_a?(Integer) &&
             report["executions"] > 1 && report["shutdown_failed"] == false
        raise VibeLauncher::Error, "Vibe shell broker completion evidence missing"
      end
    end

    private

    # Creates one host-only evidence file without following or replacing links.
    def write_private(path, bytes)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) { |file| file.write(bytes) }
    end
  end
end
