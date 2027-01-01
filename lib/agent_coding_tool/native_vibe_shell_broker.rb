# frozen_string_literal: true

require "etc"
require "socket"
require_relative "../../examples/vibe_launcher/prototype"

module AgentCodingTool
  # Credential-free protocol-v2 endpoint. All model-selected execution, including
  # file reads, goes through Seatbelt and ACT's ordinary process-group runner.
  class NativeVibeShellBroker
    SANDBOX = "/usr/bin/sandbox-exec"
    MAX_REQUEST = 64 * 1024 * 1024
    MAX_REPLY = 64 * 1024 * 1024
    SYSTEM_ROOTS = %w[/System/Library /usr/lib /usr/share /private/var/db/dyld /bin /usr/bin /usr/sbin
                      /opt/homebrew/bin /opt/homebrew/sbin /opt/homebrew/Cellar /opt/homebrew/opt
                      /opt/homebrew/lib /opt/homebrew/share /opt/homebrew/Frameworks].freeze
    READ_FILE = <<~'RUBY_CODE'.freeze
      begin
        File.open(ARGV.fetch(0), File::RDONLY | File::NONBLOCK | File::NOFOLLOW) do |source|
          source.binmode
          puts source.stat.file? ? [source.read(Integer(ARGV.fetch(1))) || "".b].pack("m0") : "null"
        end
      rescue Errno::ENOENT, Errno::EACCES, Errno::EPERM, Errno::ENOTDIR
        puts "null"
      end
    RUBY_CODE

    # Queries only the pinned Vibe interpreter's installation paths. Python
    # remains the Vibe runtime, not the ACT broker or command supervisor.
    PYTHON_ROOT_QUERY = "import json,os,sys; print(json.dumps([sys.prefix,sys.base_prefix,os.path.dirname(os.path.realpath(sys.executable))]))"

    # Returns the exact Ruby executable and read-only runtime directories used
    # by the confined binary-safe file reader.
    def self.ruby_roots
      root_keys = %w[bindir libdir rubylibdir archdir]
      (root_keys.map { |key| RbConfig::CONFIG[key] } + [File.dirname(File.realpath(RbConfig.ruby))]).compact.uniq
    end

    # Generates the deny-default profile for the bound task copy, interpreter
    # installations and private scratch. Path literals are serialized, not interpolated as code.
    def self.profile(config)
      forbidden = ["/", Etc.getpwuid(Process.uid).dir, "/Users", "/private/tmp", "/opt", "/opt/homebrew"]
      rules = [
        "(version 1)", "(deny default)", "(allow file-read-metadata)",
        "(allow sysctl-read)", "(allow process-fork)", "(allow process-exec)",
        "(allow process-info* (target self))", "(allow signal (target self))",
        '(allow file-read-data (literal "/"))',
        '(allow file-read* file-write-data (literal "/dev/null"))',
        '(allow file-read* (literal "/dev/random") (literal "/dev/urandom"))'
      ]
      roots = config.fetch("python_roots")
      unless roots.is_a?(Array) && roots.length == 3 && roots.all? { |path| path.is_a?(String) && path.start_with?("/") }
        raise VibeLauncher::Error, "invalid Vibe Python runtime roots"
      end
      (SYSTEM_ROOTS + roots + ruby_roots).uniq.sort.each do |path|
        next unless File.directory?(path)
        [path, File.realpath(path)].uniq.sort.each do |location|
          raise VibeLauncher::Error, "unsafe runtime root" if forbidden.include?(location)
          rules << "(allow file-read* file-map-executable (subpath #{JSON.generate(location)}))"
        end
      end
      [config.fetch("workspace"), config.fetch("home"), config.fetch("tmp")].each do |path|
        rules << "(allow file-read* (subpath #{JSON.generate(path)}))"
      end
      [*config.fetch("writers"), config.fetch("home"), config.fetch("tmp")].each do |path|
        rules << "(allow file-write* (subpath #{JSON.generate(path)}))"
      end
      rules.concat(['(deny file-read* file-write* (regex #".*/[.]git(/|$)"))', "(deny network*)"]).join("\n") + "\n"
    end

    # Binds one broker to its host-owned config and its process-runner factory.
    # The factory is injectable only for local tests without external processes.
    def initialize(config, runner_factory: nil)
      @config = config
      @workspace = config.fetch("workspace")
      @env = { "HOME" => config.fetch("home"), "ZDOTDIR" => config.fetch("home"),
               "TMPDIR" => config.fetch("tmp"), "LANG" => "C", "LC_ALL" => "C",
               "PATH" => "/usr/bin:/bin:/usr/sbin:/opt/homebrew/bin:/opt/homebrew/sbin", "SHELL" => "/bin/bash" }
      @runner_factory = runner_factory || lambda do |on_spawn|
        VibeLauncher::CommandRunner.new(on_spawn: on_spawn, capture_limit: MAX_REPLY, require_complete_capture: true)
      end
      @lock = Mutex.new
      @groups = {}
      @clients = []
      @initialized = false
      @executions = 0
      @stopping = false
      @shutdown_failed = false
    end

    # Serves a private Unix socket only while its ACT-owned parent pipe is open.
    # Stops active command groups and waits for the request threads before reporting.
    def serve(parent: $stdin)
      smoke = run(["/bin/sh", "-c", "printf ready"], @workspace, 10)
      unless smoke["exitCode"] == 0 && smoke["stdout"] == "ready"
        raise VibeLauncher::Error, "Seatbelt startup probe failed"
      end
      server = UNIXServer.new(@config.fetch("socket"))
      File.chmod(0o600, @config.fetch("socket"))
      File.open(@config.fetch("ready"), File::WRONLY | File::CREAT | File::EXCL, 0o600) {}
      loop do
        readable = IO.select([parent, server], nil, nil, 0.1)&.first || []
        break if @stopping || readable.include?(parent)
        if readable.include?(server)
          client = server.accept_nonblock(exception: false)
          unless client == :wait_readable
            @clients << [client, Thread.new(client) { |connection| handle(connection) }]
          end
        end
        @clients.reject! { |_client, thread| thread.join(0) }
      end
    ensure
      server&.close
      shutdown
      report = { "initialized" => @initialized, "executions" => @executions, "shutdown_failed" => @shutdown_failed }
      File.open(@config.fetch("report"), File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
        file.write(JSON.generate(report) + "\n")
      end
      raise VibeLauncher::Error, "sandbox command cleanup failed" if @shutdown_failed
    end

    # Signal traps only request shutdown; the normal server path owns cleanup.
    def request_stop
      @stopping = true
    end

    # Dispatches only the exact supported Vibe RPC methods.
    def dispatch(method, params)
      if method == "agent/initialize"
        @lock.synchronize do
          unless params == { "protocolVersion" => 2, "vibeVersion" => VibeLauncher::VIBE_VERSION } && !@initialized
            raise VibeLauncher::Error, "unsupported sandbox handshake"
          end
          @initialized = true
        end
        return { "protocolVersion" => 2, "workspace" => @workspace, "python" => @config.fetch("python"), "tools" => [] }
      end
      raise VibeLauncher::Error, "sandbox handshake required" unless @lock.synchronize { @initialized }

      case method
      when "sandbox/execute"
        VibeLauncher::Validate.fields(params, %w[command cwd timeout], "sandbox execute")
        raise VibeLauncher::Error, "invalid shell command" unless params["command"].is_a?(String)
        timeout = params["timeout"]
        VibeLauncher::Validate.number(timeout, "sandbox timeout") unless timeout.nil?
        run(["/bin/sh", "-c", params["command"]], params["cwd"], timeout)
      when "sandbox/readFile"
        VibeLauncher::Validate.fields(params, %w[path maxBytes], "sandbox read")
        path = params["path"]
        raise VibeLauncher::Error, "relative sandbox read path" unless path.is_a?(String) && path.start_with?("/")
        maximum = VibeLauncher::Validate.integer(params["maxBytes"], "sandbox read bytes", minimum: 0, maximum: MAX_REPLY / 2)
        result = run([RbConfig.ruby, "--disable-gems", "-e", READ_FILE, path, maximum.to_s], "/", nil)
        raise VibeLauncher::Error, "sandbox read failed" unless result["exitCode"] == 0
        content = result.fetch("stdout").strip
        unless content == "null" || [content.unpack1("m0")].pack("m0") == content
          raise VibeLauncher::Error, "invalid sandbox read response"
        end
        { "contentBase64" => content == "null" ? nil : content }
      else
        raise VibeLauncher::Error, "unsupported sandbox method"
      end
    end

    private

    # Allows only the helper root or a canonical directory inside the task copy.
    def cwd(value)
      raise VibeLauncher::Error, "relative sandbox cwd" unless value.is_a?(String) && value.start_with?("/")
      path = File.realpath(value)
      unless File.directory?(path) && (path == "/" || path == @workspace || path.start_with?("#{@workspace}/"))
        raise VibeLauncher::Error, "sandbox cwd outside workspace"
      end
      path
    end

    # Runs the fixed Seatbelt executable with a credential-free environment.
    # Registers an owned group before waiting so parent loss can cancel it.
    def run(argv, directory, timeout)
      directory = cwd(directory)
      pid = nil
      on_spawn = lambda do |child|
        @lock.synchronize do
          pid = child
          @groups[child] = true
          kill_group(child) if @stopping
        end
      end
      @lock.synchronize do
        raise VibeLauncher::Error, "sandbox stopping" if @stopping
        @executions += 1
      end
      result = @runner_factory.call(on_spawn).run([SANDBOX, "-f", @config.fetch("profile"), *argv],
                                                cwd: directory, env: @env, seconds: timeout)
      unless result.status
        @lock.synchronize { @shutdown_failed = true }
        raise VibeLauncher::Error, "sandbox child was not reaped"
      end
      raise Timeout::Error, "sandbox command timed out" if result.timed_out
      if result.interrupted || result.stdout_truncated || result.stderr_truncated ||
         result.stdout.bytesize + result.stderr.bytesize > MAX_REPLY
        raise VibeLauncher::Error, "sandbox command incomplete"
      end
      { "exitCode" => result.status.termsig ? -result.status.termsig : result.code,
        "stdout" => result.stdout.dup.force_encoding(Encoding::UTF_8).scrub,
        "stderr" => result.stderr.dup.force_encoding(Encoding::UTF_8).scrub }
    ensure
      @lock.synchronize { @groups.delete(pid) } if pid
    end

    # Processes exactly one bounded newline-delimited JSON request per connection.
    def handle(client)
      request = {}
      begin
        raw = client.gets(MAX_REQUEST + 1)
        unless raw && raw.bytesize <= MAX_REQUEST && raw.end_with?("\n")
          raise VibeLauncher::Error, "invalid sandbox request"
        end
        request = JSON.parse(raw)
        unless request.is_a?(Hash) && request["jsonrpc"] == "2.0" && request["params"].is_a?(Hash)
          raise VibeLauncher::Error, "invalid sandbox request"
        end
        reply = { "result" => dispatch(request["method"], request["params"]) }
      rescue Timeout::Error
        reply = { "error" => { "code" => -32001, "message" => "sandbox command timed out" } }
      rescue VibeLauncher::Error, JSON::ParserError, ArgumentError, TypeError, KeyError, SystemCallError
        reply = { "error" => { "code" => -32000, "message" => "sandbox request failed" } }
      end
      reply.merge!("jsonrpc" => "2.0", "id" => request.is_a?(Hash) ? request["id"] : nil)
      wire = JSON.generate(reply) + "\n"
      if wire.bytesize > MAX_REPLY
        wire = JSON.generate("jsonrpc" => "2.0", "id" => reply["id"],
                             "error" => { "code" => -32000, "message" => "sandbox reply exceeds transport bound" }) + "\n"
      end
      client.write(wire)
    rescue IOError, SystemCallError
      nil
    ensure
      client.close unless client.closed?
    end

    # Stops the owned helper group before observing descendants. Vibe's
    # helper starts Bash in its own group, which must be stopped and killed
    # before the parent disappears. Observation failure refuses completion.
    def kill_group(pid)
      groups = []
      begin
        Process.kill("STOP", -pid)
        groups << pid
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        loop do
          rows = process_rows
          children = rows.group_by { |row| row[1] }
          pending = rows.select { |row| groups.include?(row[2]) }
          owned = {}
          until pending.empty?
            row = pending.shift
            next if owned.key?(row[0])
            owned[row[0]] = row
            pending.concat(children.fetch(row[0], []))
          end
          nested = owned.values.map { |row| row[2] }.uniq - groups
          nested.each do |group|
            leader = owned[group]
            unless group > 1 && group != Process.getpgrp && leader && leader[2] == group
              raise VibeLauncher::Error, "unverified nested sandbox process group"
            end
            Process.kill("STOP", -group)
            groups << group
          rescue Errno::ESRCH
            # The group exited between observation and the stop signal.
            next
          end
          break if nested.empty? && owned.values.all? { |row| row[3].start_with?("T", "Z") }
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            raise VibeLauncher::Error, "sandbox process groups did not stop"
          end
          sleep(0.01)
        end
      rescue Errno::ESRCH
        # Original group exited before it could be stopped.
        nil
      rescue VibeLauncher::Error, SystemCallError
        @shutdown_failed = true
      ensure
        # Never leave a group we stopped suspended, even on observation error.
        ([pid] + groups).uniq.reverse_each do |group|
          Process.kill("KILL", -group)
        rescue Errno::ESRCH
          nil
        rescue SystemCallError
          @shutdown_failed = true
        end
      end
    end

    # Reads only numeric process identities and states using the host's fixed
    # ps executable. No command lines, worker input, or credentials are used.
    def process_rows
      result = VibeLauncher::CommandRunner.new.run(
        ["/bin/ps", "-axo", "pid=,ppid=,pgid=,state="],
        cwd: @workspace, env: @env, seconds: 2)
      unless result.code == 0 && result.stderr.empty? && !result.timed_out &&
             !result.interrupted && !result.stdout_truncated && !result.stderr_truncated
        raise VibeLauncher::Error, "sandbox process observation failed"
      end
      result.stdout.lines.map do |line|
        fields = line.split
        unless fields.length == 4 && fields.first(3).all? { |field| field.match?(/\A\d+\z/) }
          raise VibeLauncher::Error, "invalid sandbox process observation"
        end
        [*fields.first(3).map(&:to_i), fields.last]
      end
    end

    # Cancels live work and closes sockets before the host can preserve a candidate.
    def shutdown
      @lock.synchronize do
        @stopping = true
        @groups.each_key { |pid| kill_group(pid) }
      end
      @clients.each { |client, _thread| client.close unless client.closed? }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      @clients.each do |_client, thread|
        remaining = [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max
        unless thread.join(remaining)
          @shutdown_failed = true
          thread.kill
          thread.join
        end
      end
    end
  end
end

# Direct host-owned broker entry. Never starts inference or an unconfined tool.
if $PROGRAM_NAME == __FILE__
  raise VibeLauncher::Error, "native Vibe shell requires macOS Seatbelt" unless RbConfig::CONFIG["host_os"].include?("darwin")
  File.umask(0o077)
  mode, filename = ARGV
  config = JSON.parse(File.binread(filename))
  profile = AgentCodingTool::NativeVibeShellBroker.profile(config)
  case mode
  when "profile"
    print profile
  when "serve"
    raise VibeLauncher::Error, "sandbox profile drift" unless File.binread(config.fetch("profile")) == profile
    broker = AgentCodingTool::NativeVibeShellBroker.new(config)
    # Parent pipe closure is the normal shutdown path.
    %w[INT TERM].each { |signal| Signal.trap(signal) { broker.request_stop } }
    broker.serve
  else
    raise VibeLauncher::Error, "unknown broker operation"
  end
end
