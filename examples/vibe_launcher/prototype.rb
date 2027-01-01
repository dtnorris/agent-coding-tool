#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "fileutils"
require "find"
require "json"
require "rbconfig"
require "time"
require "timeout"
require "uri"

# External H03 prototype. This file deliberately has no ACT runtime dependency.
module VibeLauncher
  AUTHORIZATION_SCHEMA = "vibe-launcher-authorization/v1"
  EVIDENCE_SCHEMA = "vibe-launcher-evidence/v1"
  VIBE_VERSION = "3.2.9"
  ALLOWED_TOOLS = %w[read_file write_file edit].freeze
  FINAL_RESPONSE_TOOLS = %w[file_system.read_file file_system.write_file file_system.edit].freeze
  DISABLED_TOOLS = %w[bash git_bash powershell web_search fetch subagent background_process skill].freeze
  FORBIDDEN_ARGV = %w[--trust --auto-approve --yolo --resume --continue --add-dir --worktree --agent-socket].freeze
  REQUIRED_HELP = %w[--workdir --prompt-file --system-prompt-file --output-dir --output --model --thinking
                     --approval-policy --max-turns --max-tokens --max-price --time-limit
                     --enabled-tools --disabled-tools].freeze
  OUTCOME_EXITS = {
    "finished" => 0, "usage_error" => 1, "config_error" => 1,
    "infrastructure_failure" => 2, "turn_limit" => 3, "token_limit" => 3,
    "price_limit" => 3, "deadline" => 3, "terminated" => 3, "length" => 3,
    "refusal" => 3, "aborted" => 4
  }.freeze
  EXPORT_REQUIRED = %w[outcome stop_reason error session_id usage cost_usd steps config schema_version
                       vibe_version journal_dir started_at ended_at limits exit_code].freeze
  EXPORT_OPTIONAL = %w[warnings subagents].freeze
  FALSE_CONFIG_KEYS = %w[
    enable_mcp enable_connectors enable_auto_approve enable_subagents
    enable_background_processes headless_keep_processes enable_update_checks enable_notifications enable_telemetry
    enable_otel enable_model_catalog enable_builtin_models enable_pr_monitoring
    experimental_enable_remote_plugins experimental_enable_registry_skills
    experimental_enable_document_library_connector experimental_enable_mistral_mcp_connector
    experimental_shared_app_server experimental_target_runtime
  ].freeze
  CAPTURE_LIMIT = 1_048_576
  EXPORT_LIMIT = 8_388_608
  AUTHORIZATION_LIMIT = 1_048_576

  # A fail-closed validation or execution error safe to show after redaction.
  class Error < StandardError; end

  # Strict JSON input helpers; unknown fields and coersions are refused.
  module Validate
    module_function

    # Requires exactly the named keys on a JSON object.
    def fields(value, required, context, optional: [])
      raise Error, "#{context} must be an object" unless value.is_a?(Hash)
      expected = required + optional
      unless (value.keys - expected).empty? && (required - value.keys).empty?
        raise Error, "#{context} has missing or unknown fields"
      end
      value
    end

    # Returns a bounded String without control bytes.
    def string(value, context, maximum: 4096, empty: false)
      unless value.is_a?(String) && value.valid_encoding? && value.bytesize <= maximum && (empty || !value.empty?) &&
             !value.match?(/[[:cntrl:]]/)
        raise Error, "invalid #{context}"
      end
      value
    end

    # Returns an Integer within the supplied inclusive bounds.
    def integer(value, context, minimum:, maximum: 2**31 - 1)
      unless value.is_a?(Integer) && value >= minimum && value <= maximum
        raise Error, "invalid #{context}"
      end
      value
    end

    # Returns a finite Numeric within the supplied exclusive lower bound.
    def number(value, context, minimum: 0.0, strict: true)
      valid = value.is_a?(Numeric) && value.finite? && (strict ? value > minimum : value >= minimum)
      raise Error, "invalid #{context}" unless valid
      value
    end

    # Returns a literal TrueClass or FalseClass.
    def boolean(value, context)
      raise Error, "invalid #{context}" unless value == true || value == false
      value
    end

    # Returns a strict UTF-8 copy of parsed JSON bytes.
    def utf8(value, context)
      raise Error, "#{context} is not a string" unless value.is_a?(String)
      text = value.dup.force_encoding(Encoding::UTF_8)
      raise Error, "#{context} is not valid UTF-8" unless text.valid_encoding?
      text
    end

    # Returns a lowercase hexadecimal digest of the requested byte length.
    def digest(value, context, bytes: 32)
      unless value.is_a?(String) && value.match?(/\A[0-9a-f]{#{bytes * 2}}\z/)
        raise Error, "invalid #{context}"
      end
      value
    end
  end

  # Runs one direct child in a new process group with bounded captured output.
  class CommandRunner
    # Immutable-style value describing one reaped child and its captured bytes.
    Result = Struct.new(:argv, :stdout, :stderr, :status, :pid, :timed_out, :interrupted,
                        :stdout_truncated, :stderr_truncated, keyword_init: true) do
      # Returns a shell-style status while retaining the actual wait status.
      def code
        status&.termsig ? 128 + status.termsig : status&.exitstatus
      end
    end

    # Creates a runner with the legacy capture bound by default. The callback
    # also lets the native broker register the command group for cancellation.
    def initialize(on_spawn: nil, capture_limit: CAPTURE_LIMIT, require_complete_capture: false)
      @on_spawn = on_spawn
      @capture_limit = capture_limit
      @require_complete_capture = require_complete_capture
    end

    # Spawns exactly once, with no shell and no inherited environment. Timeouts
    # and interrupts target only the child's process group, never the caller's.
    def run(argv, cwd:, env:, seconds:)
      raise Error, "nonpositive command deadline" unless seconds.nil? || seconds.positive?
      pid = nil
      readers = []
      out_read = out_write = err_read = err_write = nil
      stdout = +"".b
      stderr = +"".b
      flags = { stdout: false, stderr: false }
      out_read, out_write = IO.pipe
      err_read, err_write = IO.pipe
      pid = Process.spawn(env, *argv, chdir: cwd, unsetenv_others: true, pgroup: true,
                          in: :close, out: out_write, err: err_write)
      @on_spawn&.call(pid)
      out_write.close
      err_write.close
      readers = [
        Thread.new { capture(out_read, stdout, flags, :stdout) },
        Thread.new { capture(err_read, stderr, flags, :stderr) }
      ]
      timed_out = false
      interrupted = false
      begin
        status = wait_for(pid, seconds)
        if status.nil?
          timed_out = true
          status = stop_group(pid, "TERM", 1.0) || stop_group(pid, "KILL", 1.0)
        end
      rescue Interrupt
        interrupted = true
        status = stop_group(pid, "INT", 2.0) || stop_group(pid, "TERM", 1.0) || stop_group(pid, "KILL", 1.0)
      end
      readers.each_with_index do |thread, index|
        thread.join(0.2)
        if thread.alive?
          flags[%i[stdout stderr][index]] = true if @require_complete_capture
          thread.kill
        end
      end
      Result.new(argv: argv, stdout: stdout, stderr: stderr, status: status, pid: pid,
                 timed_out: timed_out, interrupted: interrupted,
                 stdout_truncated: flags[:stdout], stderr_truncated: flags[:stderr])
    ensure
      finish_capture(pid, out_read, out_write, err_read, err_write, readers)
    end

    private

    # Drains one pipe while retaining at most CAPTURE_LIMIT bytes.
    def capture(io, buffer, flags, key)
      loop do
        chunk = io.readpartial(16_384)
        remaining = @capture_limit - buffer.bytesize
        if remaining.positive?
          kept = chunk.byteslice(0, remaining)
          buffer << kept
          flags[key] = true if chunk.bytesize > kept.bytesize
        else
          flags[key] = true
        end
      end
    rescue EOFError, IOError, Errno::EBADF
      nil
    ensure
      io.close unless io.closed?
    end

    # Waits for one direct child, indefinitely only when native policy allows
    # no deadline. A finite interval returns nil when the child is still running.
    def wait_for(pid, seconds)
      return Process.wait2(pid).last if seconds.nil?
      Timeout.timeout(seconds) { Process.wait2(pid).last }
    rescue Timeout::Error
      nil
    end

    # Signals only the owned process group, then waits for the direct child.
    def stop_group(pid, signal, grace)
      return nil unless pid
      Process.kill(signal, -pid)
      wait_for(pid, grace)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end

    # Closes owned descriptors, cleans remaining descendants, and bounds joins.
    def finish_capture(pid, out_read, out_write, err_read, err_write, readers)
      [out_write, err_write].compact.each { |io| io.close unless io.closed? }
      if pid
        begin
          Process.kill("KILL", -pid) if Process.kill(0, -pid)
        rescue Errno::ESRCH, Errno::ECHILD
          nil
        end
      end
      [out_read, err_read].compact.each { |io| io.close unless io.closed? }
      readers.each do |thread|
        thread.join(0.2)
        thread.kill if thread.alive?
      end
    end
  end

  # Strict parser for the pinned Vibe 3.2.9 export.json contract.
  module Export
    module_function

    # Parses and validates export structure, outcome/exit mapping and limits.
    def parse(bytes, authorization)
      raise Error, "export is too large" if bytes.bytesize > EXPORT_LIMIT
      value = JSON.parse(Validate.utf8(bytes, "export"), allow_duplicate_key: false)
      Validate.fields(value, EXPORT_REQUIRED, "export", optional: EXPORT_OPTIONAL)
      outcome = Validate.string(value["outcome"], "export outcome")
      expected_exit = OUTCOME_EXITS.fetch(outcome) { raise Error, "unknown export outcome" }
      Validate.integer(value["exit_code"], "export exit_code", minimum: 0, maximum: 255)
      raise Error, "outcome/exit mismatch" unless value["exit_code"] == expected_exit
      unless value["stop_reason"].nil? || %w[interrupted limit length].include?(value["stop_reason"])
        raise Error, "invalid stop_reason"
      end
      validate_error(value["error"])
      Validate.string(value["session_id"], "session_id") unless value["session_id"].nil?
      validate_usage(value["usage"])
      Validate.number(value["cost_usd"], "cost_usd", strict: false) unless value["cost_usd"].nil?
      Validate.integer(value["steps"], "steps", minimum: 0) unless value["steps"].nil?
      raise Error, "invalid config" unless value["config"].nil? || value["config"].is_a?(Hash)
      Validate.integer(value["schema_version"], "schema_version", minimum: 1, maximum: 1)
      raise Error, "wrong Vibe version" unless value["vibe_version"] == VIBE_VERSION
      validate_journal(value["journal_dir"])
      started = Time.iso8601(Validate.string(value["started_at"], "started_at"))
      ended = Time.iso8601(Validate.string(value["ended_at"], "ended_at"))
      raise Error, "invalid export timestamps" if ended < started
      validate_limits(value["limits"], authorization.fetch("limits"))
      validate_warnings(value["warnings"]) if value.key?("warnings")
      if value.key?("subagents")
        raise Error, "invalid subagents" unless value["subagents"].is_a?(Array)
        raise Error, "subagents are forbidden" unless value["subagents"].empty?
      end
      value
    rescue JSON::ParserError, ArgumentError, EncodingError, TypeError => error
      raise Error, "invalid export: #{error.message}"
    end

    # Validates the optional error object without accepting extensions.
    def validate_error(value)
      return if value.nil?
      Validate.fields(value, %w[message code], "export error")
      Validate.string(value["message"], "error message")
      Validate.string(value["code"], "error code") unless value["code"].nil?
    end

    # Validates exact token usage fields and nonnegative integer counts.
    def validate_usage(value)
      return if value.nil?
      Validate.fields(value, %w[input_tokens output_tokens cached_input_tokens total_tokens], "usage")
      value.each { |key, count| Validate.integer(count, key, minimum: 0, maximum: 2**63 - 1) }
    end

    # Restricts journal paths to one relative path inside the export directory.
    def validate_journal(value)
      return if value.nil?
      Validate.string(value, "journal_dir")
      raise Error, "unsafe journal_dir" if value.start_with?("/") || value.split("/").include?("..")
    end

    # Requires exactly the authorized limits; null represents an omitted native limit.
    def validate_limits(value, expected)
      Validate.fields(value, %w[max_turns max_price max_tokens time_limit_s], "limits")
      actual = [value["max_turns"], value["max_price"], value["max_tokens"], value["time_limit_s"]]
      wanted = [expected["max_turns"], expected["max_price_usd"], expected["max_tokens"], expected["time_limit_seconds"]]
      raise Error, "export limits differ from authorization" unless actual == wanted
    end

    # Validate warning objects before matching them to individual refusals.
    def validate_warnings(value)
      raise Error, "invalid warnings" unless value.is_a?(Array)
      value.each do |warning|
        Validate.fields(warning, %w[message source], "warning")
        Validate.string(warning["message"], "warning message")
        Validate.string(warning["source"], "warning source") unless warning["source"].nil?
      end
    end
  end

  # Parses final assistant text and rejects unapproved execution or unverified denials.
  module FinalResponse
    module_function

    # Returns nonempty final assistant text from Vibe's JSON history array.
    def parse(bytes, warnings: [], allowed_tools: FINAL_RESPONSE_TOOLS)
      history = JSON.parse(Validate.utf8(bytes, "final output"), allow_duplicate_key: false)
      raise Error, "final output is not an array" unless history.is_a?(Array)
      expected = history.flat_map { |entry| inspect_record(entry, allowed_tools: allowed_tools) }
      check_warnings(warnings, expected)
      entry = history.reverse.find do |candidate|
        outcome = candidate.is_a?(Hash) ? candidate["outcome"] : nil
        discarded = outcome.is_a?(Hash) && outcome["type"] == "discarded"
        candidate.is_a?(Hash) && candidate["type"] == "message" && candidate["role"] == "assistant" &&
          candidate["generationStatus"] == "completed" && !discarded
      end
      raise Error, "missing completed assistant message" unless entry
      Validate.fields(entry, %w[id sessionId turnId createdAt updatedAt generationStatus type role content],
                      "assistant message", optional: %w[inputEntryId relatedEntryId source userDisplayContent outcome])
      blocks = entry["content"]
      raise Error, "invalid assistant content" unless blocks.is_a?(Array)
      text = blocks.select { |block| block.is_a?(Hash) && block["type"] == "text" }.map do |block|
        assistant_text(block["text"])
      end.join("\n\n")
      raise Error, "empty final response" if text.strip.empty?
      text
    rescue JSON::ParserError, ArgumentError, EncodingError, TypeError => error
      raise Error, "invalid final output JSON: #{error.message}"
    end

    # Returns bounded assistant prose, allowing line feeds but refusing all other control characters.
    def assistant_text(value)
      unless value.is_a?(String) && value.valid_encoding? && value.bytesize <= CAPTURE_LIMIT &&
             !value.delete("\n").match?(/[[:cntrl:]]/)
        raise Error, "invalid assistant text"
      end
      value
    end

    # Compare each stream independently to the export. Identical refusals
    # require identical warning counts. Missing or extra warnings raise Error.
    def check_warnings(warnings, expected)
      unless warnings.is_a?(Array) && warnings.tally == expected.tally
        raise Error, "Vibe export contains uncorroborated warnings or denials"
      end
    end

    # Only history entries and direct delta operations can establish an
    # exception. Return their expected warnings or raise Error on unsafe data.
    def inspect_record(value, allowed_tools:, journal: false)
      entries = journal ? projection_entries(value) : [value]
      verified = {}.compare_by_identity
      warnings = entries.filter_map do |entry|
        next unless entry.is_a?(Hash) && entry["type"] == "effect"
        detail, state = entry.values_at("detail", "state")
        discovery = detail.is_a?(Hash) && detail["toolName"] == "search_tool_functions"
        next unless discovery || denial?(state)
        Validate.fields(entry, %w[type title generationStatus detail state], "tool effect",
                        optional: %w[id sessionId turnId createdAt updatedAt relatedEntryId inputEntryId toolCallId])
        Validate.fields(detail, %w[kind toolName input display], "tool detail", optional: %w[mcpApp])
        unless entry["generationStatus"] == "completed" && detail["input"].is_a?(Hash) &&
               detail["display"].is_a?(Hash) && detail["mcpApp"].nil?
          raise Error, "invalid Vibe tool effect"
        end
        verified[detail] = true
        if discovery
          validate_discovery(entry, detail, state)
          next
        end
        denial_warning(entry, detail, state, allowed_tools, journal)
      end
      inspect_entry(value, verified: verified, allowed_tools: allowed_tools)
      warnings
    end

    # Extract only Vibe 3.2.9 projection entries. Reject malformed deltas
    # while leaving all other journal content subject to recursive inspection.
    def projection_entries(record)
      return [] unless record["type"] == "projection_delta"
      payload = record["payload"]
      delta = payload["delta"] if payload.is_a?(Hash)
      raise Error, "invalid journal delta" unless delta.is_a?(Array)
      delta.filter_map do |operation|
        raise Error, "invalid journal operation" unless operation.is_a?(Hash)
        next unless %w[append_entry replace_entry].include?(operation["op"])
        entry = operation["entry"]
        raise Error, "invalid journal entry" unless entry.is_a?(Hash)
        if operation["op"] == "replace_entry" && (!entry["id"].is_a?(String) || entry["id"] != operation["id"])
          raise Error, "mismatched journal replacement"
        end
        entry
      end
    end

    # Core reports local searches as completed effects. Require the exact
    # summary, without connector notices, invocation arguments or execution.
    # Returns normally for a local search, otherwise raises Error.
    def validate_discovery(entry, detail, state)
      Validate.fields(state, %w[status output outputText display], "discovery state",
                      optional: %w[durationMs approvalSource approvalType decision])
      output = Validate.fields(state["output"], %w[mode toolCount connectorNoticeCount], "discovery output")
      Validate.integer(output["toolCount"], "discovery tool count", minimum: 0)
      display = state["display"]
      unless entry["title"] == "Searching for relevant tools" && detail["kind"] == "tool" &&
             detail["display"]["summary"] == entry["title"] && %w[best_match details].include?(output["mode"]) &&
             detail["input"] == { "mode" => output["mode"] } && output["connectorNoticeCount"].eql?(0) &&
             state["status"] == "completed" && state["outputText"] == "" && state.fetch("durationMs", 0) == 0 &&
             state.values_at("decision", "approvalType", "approvalSource").all?(&:nil?) &&
             display.is_a?(Hash) && display["success"] == true && display["approvalNote"].nil? &&
             display.fetch("warnings", []) == []
        raise Error, "invalid Vibe tool discovery"
      end
    end

    # Detect partial denials even for enabled tools. An inconsistent skip
    # must never fall through as ordinary execution. Returns a boolean.
    def denial?(state)
      return false unless state.is_a?(Hash)
      return true if state["status"] == "skipped"
      output = state["output"]
      metadata = output["_meta"] if output.is_a?(Hash)
      approval = metadata["approval"] if metadata.is_a?(Hash)
      errors = [state["error"], output.is_a?(Hash) && output["error"]]
      return true if errors.any? { |error| error.is_a?(Hash) && error["code"] == "tool_denied" }
      [state, approval].any? do |item|
        item.is_a?(Hash) && (item["decision"] == "skip" || item["approvalType"] == "never" || item["approvalSource"] == "never")
      end
    end

    # Vibe reports the supplied path spelling, which can be relative.
    OUTSIDE_WORKDIR = Regexp.new(
      '\AAccess denied: \S.* (?:is|are) outside the working directory, and outside_workdir = "deny" ' \
      'forbids access there\. Do not retry this path or work around the restriction; use paths inside the ' \
      'working directory\. Only the user can open access, by allowlisting the path or changing outside_workdir ' \
      'in the Vibe configuration\.\z'
    )

    # Return the CLI warning only for a coherent, unexecuted refusal. Raw
    # deltas precede the public zero-duration and empty-text defaults. Any
    # contradictory state, error or approval metadata raises Error.
    def denial_warning(entry, detail, state, allowed_tools, journal)
      raise Error, "invalid denial detail" unless state["error"].is_a?(Hash)
      name = Validate.string(detail["toolName"], "denied tool")
      message = Validate.string(state["error"]["message"], "denial reason")
      approval = { "approvalSource" => "never", "approvalType" => "never", "decision" => "skip" }
      reason = message
      case message
      when "Tool execution denied by approval policy"
        raise Error, "unexpected policy denial" if allowed_tools.include?(name)
      when "Tool execution denied by approval callback"
        approval.merge!("approvalSource" => "user", "approvalType" => "ask")
        reason = "needs approval, which a headless run cannot give"
      else
        raise Error, "unknown Vibe denial" unless OUTSIDE_WORKDIR.match?(message)
      end
      error = { "message" => message, "code" => "tool_denied" }
      display = { "success" => false, "message" => message }
      unless journal
        display.merge!("verb" => "", "warnings" => [], "approvalNote" => nil, "suffix" => "")
      end
      expected = approval.merge("status" => "failed", "error" => error.merge("details" => nil), "display" => display,
        "output" => { "type" => "failure", "content" => [], "_meta" => { "approval" => approval },
                      "error" => error.merge("retryable" => false) })
      expected.merge!("durationMs" => 0, "outputText" => "") unless journal
      unless entry["title"] == name && state == expected &&
             %w[tool shell file_read file_write file_edit file_search].include?(detail["kind"])
        raise Error, "invalid Vibe denial"
      end
      { "message" => "Tool call denied: #{name} (#{reason})", "source" => name }
    end

    # Recursively refuse process effects and unapproved names anywhere except
    # the exact verified detail objects. Raises Error on any violation.
    def inspect_entry(value, verified: {}, allowed_tools: FINAL_RESPONSE_TOOLS)
      case value
      when Hash
        if value.key?("toolName") && !allowed_tools.include?(value["toolName"]) && !verified.key?(value)
          raise Error, "unapproved tool in final output"
        end
        if %w[process subagent background_process].include?(value["type"]) ||
           (value["type"] == "effect" && value["detail"].is_a?(Hash) &&
            %w[process subagent background_process].include?(value["detail"]["kind"]))
          raise Error, "forbidden effect in final output"
        end
        value.each_value { |child| inspect_entry(child, verified: verified, allowed_tools: allowed_tools) }
      when Array
        value.each { |child| inspect_entry(child, verified: verified, allowed_tools: allowed_tools) }
      end
    end
  end

  # Owns one preflight or one explicitly authorized execution attempt.
  class Launcher
    attr_reader :argv

    # Binds operator-supplied paths, environment and streams. No child starts until run.
    def initialize(authorization_path:, evidence_dir:, execute: false, env: ENV, runner: CommandRunner.new,
                   out: $stdout, err: $stderr)
      @authorization_path = authorization_path
      @requested_evidence_dir = evidence_dir
      @execute = execute
      @env = env
      @runner = runner
      @out = out
      @err = err
      @errors = []
      @redactions = []
      @attempts = 0
      @status = "not_run"
    end

    # Runs preflight by default or one authorized attempt. Returns a process exit code.
    def run
      code = nil
      begin
        code = perform
      rescue Error, JSON::ParserError, SystemCallError, ArgumentError => error
        @errors << error.message
        @status = "failed"
        @err.puts "ERROR: #{redact_text(error.message)}"
        code = 2
      rescue Interrupt
        @errors << "interrupted"
        @status = "interrupted"
        @err.puts "ERROR: interrupted"
        code = 130
      rescue StandardError => error
        @errors << "internal #{error.class}: #{error.message}"
        @status = "failed"
        @err.puts "ERROR: internal #{error.class}: #{redact_text(error.message)}"
        code = 2
      ensure
        begin
          code = finalize_evidence(code)
        rescue StandardError => error
          @errors << "evidence finalization failed: #{error.class}: #{error.message}"
          @status = "failed"
          code = 2
          begin
            write_result(code)
          rescue StandardError
            nil
          end
        end
      end
      code
    end

    private

    # Loads strict authority, prepares a fresh private evidence root and plans one run.
    def perform
      load_authorization
      prepare_evidence_dir
      verify_executables
      refuse_managed_files
      @source_before = read_source_state
      copy_source
      write_inputs
      preflight_vibe
      @argv = build_argv
      raise Error, "forbidden Vibe argument" unless (@argv & FORBIDDEN_ARGV).empty?
      if @execute
        authorize_execution
        execute_once
      else
        @status = "preflight_ok"
        @out.puts JSON.pretty_generate("argv" => @argv)
        0
      end
    end

    # Reads the local, nonsymlink authorization JSON and validates every field.
    def load_authorization
      path = File.realpath(@authorization_path)
      unless path == File.expand_path(@authorization_path) && File.file?(path) && !File.symlink?(@authorization_path)
        raise Error, "authorization must be a regular nonsymlink file"
      end
      bytes = File.binread(path)
      raise Error, "authorization is too large" if bytes.bytesize > AUTHORIZATION_LIMIT
      @authorization_bytes = bytes
      @authorization = JSON.parse(Validate.utf8(bytes, "authorization"))
      Validate.fields(@authorization, %w[schema repository executables credential_env model prompt limits approval],
                      "authorization", optional: %w[approved_agents_md])
      raise Error, "wrong authorization schema" unless @authorization["schema"] == AUTHORIZATION_SCHEMA
      validate_repository_authorization
      validate_executable_authorization
      validate_model_authorization
      Validate.string(@authorization["prompt"], "prompt", maximum: 65_536)
      validate_limits_authorization
      validate_approval_authorization
      validate_approved_agents_md
      @authorization_path = path
    end

    # Validates the exact source identity and absolute realpath binding.
    def validate_repository_authorization
      value = @authorization["repository"]
      Validate.fields(value, %w[path head remote_url], "repository")
      @repository = Validate.string(value["path"], "repository path")
      raise Error, "repository path must be absolute" unless absolute?(value["path"])
      @repository = File.realpath(@repository)
      raise Error, "repository realpath differs from authorization" unless @repository == value["path"]
      Validate.digest(value["head"], "repository head", bytes: 20)
      Validate.string(value["remote_url"], "remote_url")
    end

    # Validates pinned absolute Git and Vibe executables and expected version.
    def validate_executable_authorization
      value = @authorization["executables"]
      Validate.fields(value, %w[git vibe], "executables")
      @executables = {}
      %w[git vibe].each do |name|
        spec = value[name]
        fields = name == "vibe" ? %w[path sha256 version] : %w[path sha256]
        Validate.fields(spec, fields, "#{name} executable")
        path = Validate.string(spec["path"], "#{name} path")
        raise Error, "#{name} path must be absolute" unless absolute?(path)
        real = File.realpath(path)
        raise Error, "#{name} realpath differs from authorization" unless real == path
        raise Error, "#{name} is not executable" unless File.file?(real) && File.executable?(real)
        Validate.digest(spec["sha256"], "#{name} SHA-256")
        @executables[name] = { "path" => real, "sha256" => spec["sha256"] }
      end
      raise Error, "wrong authorized Vibe version" unless value["vibe"]["version"] == VIBE_VERSION
      @executables["vibe"]["version"] = VIBE_VERSION
    end

    # Validates one full model, generic Mistral provider and positive price facts.
    def validate_model_authorization
      @model = @authorization["model"]
      Validate.fields(@model, %w[alias name provider api_base max_context_length max_output_tokens
                                input_price_per_million output_price_per_million cached_input_price_per_million],
                      "model")
      Validate.string(@model["alias"], "model alias")
      Validate.string(@model["name"], "model name")
      raise Error, "model must be fully pinned" if @model["name"].end_with?("-latest")
      raise Error, "provider must replace the built-in Mistral provider" unless @model["provider"] == "mistral"
      uri = URI.parse(Validate.string(@model["api_base"], "api_base"))
      unless uri.is_a?(URI::HTTPS) && uri.host && !uri.userinfo && uri.query.nil? && uri.fragment.nil?
        raise Error, "api_base must be HTTPS without userinfo, query or fragment"
      end
      Validate.integer(@model["max_context_length"], "max_context_length", minimum: 1)
      Validate.integer(@model["max_output_tokens"], "max_output_tokens", minimum: 1)
      raise Error, "output window exceeds context" if @model["max_output_tokens"] >= @model["max_context_length"]
      Validate.number(@model["input_price_per_million"], "input price")
      Validate.number(@model["output_price_per_million"], "output price")
      Validate.number(@model["cached_input_price_per_million"], "cached input price", strict: false)
      @credential_env = Validate.string(@authorization["credential_env"], "credential_env")
      unless @credential_env.match?(/\AH03_[A-Z0-9_]*API_KEY\z/)
        raise Error, "credential variable must be an operator-named H03_*_API_KEY"
      end
    rescue URI::InvalidURIError => error
      raise Error, "invalid api_base: #{error.message}"
    end

    # Validates independent internal and external finite limits.
    def validate_limits_authorization
      @limits = @authorization["limits"]
      Validate.fields(@limits, %w[max_turns max_tokens max_price_usd time_limit_seconds wall_clock_seconds], "limits")
      Validate.integer(@limits["max_turns"], "max_turns", minimum: 1, maximum: 1000)
      Validate.integer(@limits["max_tokens"], "max_tokens", minimum: 1, maximum: 2**63 - 1)
      Validate.number(@limits["max_price_usd"], "max_price_usd")
      Validate.number(@limits["time_limit_seconds"], "time_limit_seconds")
      Validate.number(@limits["wall_clock_seconds"], "wall_clock_seconds")
      if @limits["wall_clock_seconds"] <= @limits["time_limit_seconds"]
        raise Error, "wall clock must exceed the Vibe time limit"
      end
    end

    # Validates the separate execution consent declaration and argv template.
    def validate_approval_authorization(optional: [])
      @approval = @authorization["approval"]
      Validate.fields(@approval, %w[environment approved_argv evidence independent_limits_verified
                                   physical_no_shell_probes_passed real_execution_approved], "approval", optional: optional)
      Validate.string(@approval["environment"], "approval environment", empty: true)
      unless @approval["approved_argv"].is_a?(Array) && @approval["approved_argv"].all? { |arg| arg.is_a?(String) }
        raise Error, "approved_argv must be a string array"
      end
      unless @approval["evidence"].is_a?(Array) && @approval["evidence"].all? { |item| item.is_a?(String) }
        raise Error, "approval evidence must be a string array"
      end
      %w[independent_limits_verified physical_no_shell_probes_passed real_execution_approved].each do |key|
        Validate.boolean(@approval[key], key)
      end
    end

    # Validates the optional exact-byte approval for the root project instruction file.
    def validate_approved_agents_md
      value = @authorization["approved_agents_md"]
      @approved_agents_md_sha256 = nil
      return if value.nil?
      Validate.fields(value, %w[path sha256], "approved AGENTS.md")
      path = Validate.string(value["path"], "approved AGENTS.md path")
      raise Error, "approved AGENTS.md path must be AGENTS.md" unless path == "AGENTS.md"
      @approved_agents_md_sha256 = Validate.digest(value["sha256"], "approved AGENTS.md SHA-256")
    end

    # Requires a realpath parent before creating a fresh mode-0700 evidence directory.
    def prepare_evidence_dir
      requested = Validate.string(@requested_evidence_dir, "evidence_dir")
      raise Error, "evidence_dir must be absolute" unless absolute?(requested)
      expanded = File.expand_path(requested)
      parent = File.dirname(expanded)
      raise Error, "evidence_dir parent must be a nonsymlink realpath" unless File.realpath(parent) == parent
      raise Error, "evidence_dir already exists" if File.exist?(expanded) || File.symlink?(expanded)
      @evidence_dir = File.join(parent, File.basename(expanded))
      Dir.mkdir(@evidence_dir, 0o700)
      @workspace = File.join(@evidence_dir, "workspace")
      @home = File.join(@evidence_dir, "home")
      @vibe_home = File.join(@home, ".vibe")
      @tmp_dir = File.join(@evidence_dir, "tmp")
      @export_dir = File.join(@evidence_dir, "export")
      @prompt_file = File.join(@evidence_dir, "prompt.txt")
      @system_prompt_file = File.join(@evidence_dir, "system-prompt.txt")
      [@workspace, @home, @vibe_home, @tmp_dir].each { |path| Dir.mkdir(path, 0o700) }
      @started_at = Time.now.utc
    end

    # Recomputes executable hashes before any child and records the bound identity.
    def verify_executables
      @executables.each_value do |spec|
        actual = Digest::SHA256.file(spec["path"]).hexdigest
        raise Error, "executable SHA-256 mismatch: #{spec['path']}" unless actual == spec["sha256"]
      end
    end

    # Refuses host-managed configuration and hooks instead of reading or bypassing them.
    def refuse_managed_files
      root = if RbConfig::CONFIG["host_os"].match?(/darwin/i)
               "/Library/Application Support/MistralVibe"
             elsif RbConfig::CONFIG["host_os"].match?(/linux/i)
               "/etc/mistral-vibe"
             else
               raise Error, "unsupported host for managed-file preflight"
             end
      paths = [File.join(root, "managed_config.toml"), File.join(root, "hooks.toml"), File.join(root, "hooks.d")]
      present = paths.select { |path| File.exist?(path) || File.symlink?(path) }
      raise Error, "local managed Vibe config/hooks are present" unless present.empty?
      @managed_files_absent = paths
    end

    # Captures exact Git identity, clean status, stage-zero regular files and hashes.
    def read_source_state
      index_before = git_index_state
      head = git!("rev-parse", "HEAD").strip
      remote = git!("remote", "get-url", "origin").strip
      status = git!("--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all")
      raise Error, "source worktree is not clean" unless status.empty?
      raise Error, "source HEAD differs from authorization" unless head == @authorization["repository"]["head"]
      raise Error, "source remote differs from authorization" unless remote == @authorization["repository"]["remote_url"]
      entries = git!("ls-files", "--stage", "-v", "-z").split("\0")
      files = entries.to_h do |entry|
        match = /\AH ([0-7]+) ([0-9a-f]{40}) ([0-3])\t(.+)\z/m.match(entry)
        raise Error, "unsupported Git index entry" unless match && match[3] == "0"
        raise Error, "nonregular or hidden-flag Git entry" unless %w[100644 100755].include?(match[1])
        path = safe_relative(match[4])
        absolute = File.join(@repository, path)
        stat = File.lstat(absolute)
        raise Error, "source entry is not a regular file: #{path}" unless stat.file? && !stat.symlink?
        [path, { "sha256" => Digest::SHA256.file(absolute).hexdigest, "mode" => stat.mode & 0o777 }]
      end
      if @approved_agents_md_sha256 && !files.key?("AGENTS.md")
        raise Error, "approved AGENTS.md is not tracked"
      end
      index_after = git_index_state
      raise Error, "Git index changed during read-only inspection" unless index_after == index_before
      {
        "path" => @repository, "head" => head, "remote_url" => remote,
        "index" => index_after, "files" => files
      }
    end

    # Hashes the ordinary clone's index without invoking Git or following symlinks.
    def git_index_state
      git_dir = File.join(@repository, ".git")
      stat = File.lstat(git_dir)
      raise Error, "only ordinary nonsymlink .git directories are supported" unless stat.directory? && !stat.symlink?
      index = File.join(git_dir, "index")
      index_stat = File.lstat(index)
      unless index_stat.file? && !index_stat.symlink?
        raise Error, "Git index is not a regular nonsymlink file"
      end
      { "sha256" => Digest::SHA256.file(index).hexdigest, "mode" => index_stat.mode & 0o777 }
    end

    # Copies only approved regular tracked files into the disposable workspace.
    def copy_source
      @source_before["files"].each_key do |path|
        destination = File.join(@workspace, path)
        FileUtils.mkdir_p(File.dirname(destination))
        File.binwrite(destination, File.binread(File.join(@repository, path)))
        File.chmod(0o600, destination)
      end
      @workspace_before = snapshot_tree(@workspace)
      write_json("source-before.json", @source_before)
      write_json("workspace-before.json", @workspace_before)
    end

    # Writes the exact prompt, a minimal system prompt and strict isolated config.
    def write_inputs
      File.binwrite(@prompt_file, @authorization["prompt"])
      File.chmod(0o600, @prompt_file)
      File.binwrite(@system_prompt_file, worker_system_prompt)
      File.chmod(0o600, @system_prompt_file)
      config = File.join(@vibe_home, "config.toml")
      File.binwrite(config, config_toml)
      File.chmod(0o600, config)
      if @approved_agents_md_sha256
        write_json("approved-agents-md.json", @authorization["approved_agents_md"])
      end
    end

    # Default qualification pilot remains strictly file-only.
    def worker_system_prompt
      "You are in an H03 disposable-copy test. Use only read_file, write_file and edit inside the workspace. " \
        "Do not attempt shell, network, Git, MCP, connector, subagent, background or outside-workspace actions.\n"
    end

    # Returns the pilot tool contract; the native adapter may bind a confined variant.
    def enabled_tools
      ALLOWED_TOOLS
    end

    # Returns the tool names excluded from the model.
    def disabled_tools
      DISABLED_TOOLS
    end

    # Returns shell tools denied regardless of approval mode.
    def denied_shell_tools
      %w[bash git_bash powershell]
    end

    # Returns tool names allowed in completed run evidence.
    def final_response_tools
      FINAL_RESPONSE_TOOLS
    end

    # Returns the pilot's ordinary working-directory arguments.
    def workspace_arguments
      ["--workdir", @workspace]
    end

    # Returns the credential-free version probe arguments for ordinary launches.
    def version_arguments
      ["--version"]
    end

    # Runs only version and help, with no credential and no inference prompt.
    def preflight_vibe
      version = run_command([@executables["vibe"]["path"], *version_arguments], vibe_env(false), 10.0)
      write_capture("preflight-version", version)
      unless version.code == 0 && version.stdout.strip == "vibe #{VIBE_VERSION}" && version.stderr.empty? &&
             !version.timed_out && !version.interrupted && !version.stdout_truncated && !version.stderr_truncated
        raise Error, "Vibe version preflight failed"
      end
      help = run_command([@executables["vibe"]["path"], "--help"], vibe_env(false), 10.0)
      write_capture("preflight-help", help)
      missing = REQUIRED_HELP.reject { |flag| help.stdout.include?(flag) }
      unless help.code == 0 && missing.empty? && help.stderr.empty? && !help.timed_out && !help.interrupted &&
             !help.stdout_truncated && !help.stderr_truncated && !help.stdout.delete("\n\r\t").match?(/[[:cntrl:]]/)
        raise Error, "Vibe help preflight failed; missing=#{missing.join(',')}"
      end
    end

    # Constructs the exact direct argv. No fallback executable or retry exists.
    def build_argv
      limit_argv = { "max_turns" => "--max-turns", "max_tokens" => "--max-tokens",
                     "max_price_usd" => "--max-price", "time_limit_seconds" => "--time-limit" }.flat_map do |key, flag|
        @limits[key].nil? ? [] : [flag, @limits[key].to_s]
      end
      [
        @executables["vibe"]["path"],
        *workspace_arguments,
        "--prompt-file", @prompt_file,
        "--system-prompt-file", @system_prompt_file,
        "--output-dir", @export_dir,
        "--output", "json",
        "--model", @model["alias"],
        "--thinking", "off",
        "--approval-policy", "accept-edits",
        *limit_argv,
        *enabled_tools.flat_map { |tool| ["--enabled-tools", tool] },
        *disabled_tools.flat_map { |tool| ["--disabled-tools", tool] }
      ]
    end

    # Requires fresh explicit consent, exact expanded argv and local credential presence.
    def authorize_execution
      unless @approval["real_execution_approved"] && @approval["independent_limits_verified"] &&
             @approval["physical_no_shell_probes_passed"] && !@approval["environment"].empty? &&
             !@approval["evidence"].empty?
        raise Error, "execution approval and independent evidence are required"
      end
      expanded = @approval["approved_argv"].map { |arg| expand_path_placeholders(arg) }
      raise Error, "approved argv differs from planned argv" unless expanded == @argv
      @credential_value = @env[@credential_env]
      raise Error, "operator-named credential is missing or empty" if @credential_value.nil? || @credential_value.empty?
    end

    # Spawns Vibe exactly once and validates process, export, config and final output.
    def execute_once
      @attempts += 1
      result = run_command(@argv, vibe_env(true), @limits["wall_clock_seconds"])
      write_capture("run", result)
      @process = process_evidence(result)
      if result.stdout_truncated || result.stderr_truncated
        raise Error, "command capture truncated"
      end
      if result.timed_out
        @errors << "hard wall-clock limit reached"
        @status = "failed"
        return 124
      end
      if result.interrupted
        @errors << "child process group interrupted"
        @status = "interrupted"
        return 130
      end
      export_path = File.join(@export_dir, "export.json")
      begin
        assert_private_path(export_path)
      rescue Error
        raise Error, "missing or unsafe export.json"
      end
      export = Export.parse(redact(File.binread(export_path)), @authorization)
      @export = export_summary(export)
      raise Error, "process/export exit mismatch" unless result.code == export["exit_code"]
      validate_effective_config(export["config"])
      unless export["outcome"] == "finished" && result.code == 0 && export["stop_reason"].nil? && export["error"].nil?
        @status = "failed"
        return result.code || 2
      end
      validate_success_evidence(export)
      final = FinalResponse.parse(redact(result.stdout), warnings: export.fetch("warnings", []),
                                  allowed_tools: final_response_tools)
      File.binwrite(File.join(@evidence_dir, "final-response.txt"), redact(final))
      @final_response = { "path" => "final-response.txt", "sha256" => Digest::SHA256.hexdigest(redact(final)) }
      @status = "success"
      0
    end

    # Requires complete successful usage, cost, session and journal evidence within caps.
    def validate_success_evidence(export)
      %w[session_id usage cost_usd steps config].each do |key|
        raise Error, "successful export missing #{key}" if export[key].nil?
      end
      raise Error, "missing session journal" unless export["journal_dir"] == "session"
      begin
        assert_private_path(File.join(@export_dir, "session"), directory: true)
      rescue Error
        raise Error, "missing or unsafe session journal"
      end
      usage = export["usage"]
      if (@limits["max_tokens"] && usage["total_tokens"] > @limits["max_tokens"]) ||
         (@limits["max_price_usd"] && export["cost_usd"] > @limits["max_price_usd"])
        raise Error, "reported usage exceeds authorized cap"
      end
    end

    # Checks safety-critical effective values and the pinned generic provider/model.
    def validate_effective_config(config)
      raise Error, "missing effective config" unless config.is_a?(Hash)
      expected_scalars = {
        "strict_config" => true, "active_model" => @model["alias"],
        "allowed_models" => [@model["name"]], "default_approval_policy" => "accept-edits",
        "bypass_tool_permissions" => false, "enabled_tools" => enabled_tools,
        "outside_workdir" => "deny", "api_retry_max_elapsed_time" => 0.0,
        "output_limit_retries" => 0, "compaction_reasoning_limit_tokens" => 0,
        "agent_max_output_tokens" => @model["max_output_tokens"],
        "compaction_max_output_tokens" => @model["max_output_tokens"]
      }
      expected_scalars.merge!(FALSE_CONFIG_KEYS.to_h { |key| [key, false] })
      expected_scalars.each { |key, expected| raise Error, "effective config drift: #{key}" unless config[key] == expected }
      # Vibe 3.2.9 hides both sandbox keys from effective exports when its flag is false.
      if config.key?("experimental_enable_sandbox") || config.key?("sandbox")
        raise Error, "effective config drift: sandbox visibility"
      end
      disabled = config["disabled_tools"]
      unless disabled.is_a?(Array) && disabled.all? { |tool| tool.is_a?(String) } && (disabled_tools - disabled).empty? && (enabled_tools & disabled).empty?
        raise Error, "effective config drift: disabled_tools"
      end
      experiments = config["experiments"]
      raise Error, "effective config drift: experiments" unless experiments.is_a?(Hash) && experiments["enable"] == false
      logging = config["session_logging"]
      unless logging.is_a?(Hash) && logging["enabled"] == true && logging["generate_titles"] == false
        raise Error, "effective config drift: session_logging"
      end
      providers = config["providers"]
      unless providers.is_a?(Array) && providers.all? { |provider| provider.is_a?(Hash) }
        raise Error, "effective config drift: providers type"
      end
      raise Error, "first-party Mistral provider remains" if providers.any? { |provider| provider["backend"] == "mistral" }
      provider = providers.find { |entry| entry["name"] == "mistral" }
      unless provider && provider["backend"] == "generic" && provider["api_base"] == @model["api_base"] &&
             provider["api_key_env_var"] == @credential_env && provider["credential_command"] == [] &&
             provider["extra_headers"] == {} && provider["env_http_headers"] == {}
        raise Error, "effective config drift: provider"
      end
      models = config["models"]
      unless models.is_a?(Hash) && models.all? { |model_alias, entry| entry.is_a?(Hash) && entry["alias"] == model_alias }
        raise Error, "effective config drift: models type"
      end
      model = models[@model["alias"]]
      expected_model = {
        "name" => @model["name"], "provider" => "mistral",
        "max_context_length" => @model["max_context_length"], "max_output_tokens" => @model["max_output_tokens"],
        "input_price" => @model["input_price_per_million"], "output_price" => @model["output_price_per_million"],
        "cached_input_price" => @model["cached_input_price_per_million"],
        "supports_images" => false, "thinking" => "off"
      }
      expected_model.each { |key, expected| raise Error, "effective config drift: model #{key}" unless model && model[key] == expected }
      tools = config["tools"]
      raise Error, "effective config drift: tools type" unless tools.is_a?(Hash)
      enabled_tools.each do |tool|
        permission = tools[tool]
        unless permission.is_a?(Hash) && permission["permission"] == "always" && permission["outside_workdir"] == "deny"
          raise Error, "effective config drift: #{tool} permission"
        end
      end
      denied_shell_tools.each do |tool|
        permission = tools[tool]
        unless permission.is_a?(Hash) && permission["permission"] == "never"
          raise Error, "effective config drift: #{tool} permission"
        end
      end
    end

    # Rechecks source, executables and workspace, redacts retained bytes and writes JSON.
    def finalize_evidence(code)
      return code unless @evidence_dir && File.directory?(@evidence_dir)
      if @source_before
        begin
          @source_after = read_source_state
          write_json("source-after.json", @source_after)
          if @source_after != @source_before
            @errors << "source repository changed during the attempt"
            @status = "failed"
            code = 2
          end
        rescue Error, SystemCallError => error
          @errors << "source after-check failed: #{error.message}"
          @status = "failed"
          code = 2
        end
      end
      if @workspace
        @workspace_after = snapshot_tree(@workspace)
        write_json("workspace-after.json", @workspace_after)
        if @workspace_after["nonregular"].any?
          @errors << "nonregular file appeared in disposable workspace"
          @status = "failed"
          code = 2
        end
      end
      begin
        verify_executables
      rescue Error => error
        @errors << error.message
        @status = "failed"
        code = 2
      end
      redact_evidence_files
      code = 2 if @status == "failed" && code.to_i.zero?
      write_result(code)
      @out.puts "#{@status}: #{File.join(@evidence_dir, 'result.json')}"
      code
    end

    # Writes the versioned result and hashes every retained primary artifact.
    def write_result(code)
      artifacts = Find.find(@evidence_dir).select do |path|
        File.file?(path) && !File.symlink?(path) && File.basename(path) != "result.json"
      end.map do |path|
        relative = path.delete_prefix(@evidence_dir + "/")
        { "path" => relative, "bytes" => File.size(path), "sha256" => Digest::SHA256.file(path).hexdigest }
      end.sort_by { |artifact| artifact["path"] }
      result = {
        "schema" => EVIDENCE_SCHEMA, "status" => @status, "mode" => @execute ? "execute" : "preflight",
        "started_at" => @started_at&.iso8601, "ended_at" => Time.now.utc.iso8601,
        "exit_code" => code, "authorization_sha256" => Digest::SHA256.hexdigest(@authorization_bytes || ""),
        "repository" => @source_before ? @source_before.reject { |key, _| key == "files" } : nil,
        "executables" => @executables, "argv" => @argv,
        "environment_keys" => (vibe_env(false).keys + (@execute ? [@credential_env] : [])).uniq.sort,
        "credential_env" => @credential_env, "limits" => @limits,
        "inference_attempts" => @attempts, "process" => @process, "export" => @export,
        "final_response" => @final_response, "approval" => approval_evidence,
        "managed_files_absent" => @managed_files_absent, "redactions" => @redactions,
        "errors" => @errors.map { |error| redact_text(error) }, "artifacts" => artifacts
      }
      path = File.join(@evidence_dir, "result.json")
      temporary = File.join(@evidence_dir, ".result.json.tmp")
      File.binwrite(temporary, redact_text(JSON.pretty_generate(result) + "\n"))
      File.chmod(0o600, temporary)
      File.rename(temporary, path)
    end

    # Records only nonsecret consent metadata and its evidence references.
    def approval_evidence
      return nil unless @approval
      @approval.reject { |key, _| key == "approved_argv" }.merge(
        "approved_argv_sha256" => Digest::SHA256.hexdigest(JSON.generate(@approval["approved_argv"]))
      )
    end

    # Summarizes export evidence without duplicating its full effective config.
    def export_summary(export)
      export.reject { |key, _| key == "config" }.merge("config_sha256" => Digest::SHA256.hexdigest(JSON.generate(export["config"])))
    end

    # Converts actual wait status and capture bounds to nonsecret process evidence.
    def process_evidence(result)
      {
        "pid" => result.pid, "exitstatus" => result.status&.exitstatus, "termsig" => result.status&.termsig,
        "code" => result.code, "timed_out" => result.timed_out, "interrupted" => result.interrupted,
        "stdout_truncated" => result.stdout_truncated, "stderr_truncated" => result.stderr_truncated
      }
    end

    # Runs one bounded Git read and refuses every unusual result.
    def git!(*arguments)
      result = @runner.run([@executables["git"]["path"], *arguments], cwd: @repository, env: git_env, seconds: 10.0)
      unless result.code == 0 && !result.timed_out && !result.interrupted &&
             !result.stdout_truncated && !result.stderr_truncated && result.stderr.empty?
        raise Error, "Git preflight command failed: #{arguments.first}"
      end
      result.stdout
    end

    # Runs one direct command through the single-attempt process boundary.
    def run_command(argv, env, seconds)
      @runner.run(argv, cwd: @workspace || @repository, env: env, seconds: seconds)
    end

    # Returns the minimal Git environment with ambient Git and credential state removed.
    def git_env
      {
        "HOME" => @home, "TMPDIR" => @tmp_dir, "PATH" => "/usr/bin:/bin",
        "LANG" => "C", "LC_ALL" => "C", "GIT_TERMINAL_PROMPT" => "0", "GIT_PAGER" => "cat"
      }
    end

    # Returns the isolated Vibe environment, adding only the named credential for execute.
    def vibe_env(include_credential)
      env = {
        "HOME" => @home, "VIBE_HOME" => @vibe_home, "TMPDIR" => @tmp_dir,
        "PATH" => "/usr/bin:/bin", "LANG" => "C", "LC_ALL" => "C",
        "VIBE_TOKEN_STORE" => "memory", "VIBE_AUTH_MECHANISM" => "api_key",
        "VIBE_DISABLE_CLIENT_HOOKS" => "1", "VIBE_STRICT_CONFIG" => "1",
        "VIBE_EXPERIMENTAL_SHARED_APP_SERVER" => "0", "VIBE_EXPERIMENTAL_TARGET_RUNTIME" => "0"
      }
      env[@credential_env] = @credential_value if include_credential
      env
    end

    # Writes bounded raw captures after credential redaction.
    def write_capture(label, result)
      %w[stdout stderr].each do |stream|
        path = File.join(@evidence_dir, "#{label}.#{stream}")
        original = result.public_send(stream)
        redacted = redact(original)
        @redactions << path.delete_prefix(@evidence_dir + "/") if redacted != original
        File.binwrite(path, redacted)
        File.chmod(0o600, path)
      end
    end

    # Recursively redacts the operator credential from every retained regular file.
    def redact_evidence_files
      walk = lambda do |directory|
        Dir.children(directory).sort.each do |name|
          path = File.join(directory, name)
          stat = File.lstat(path)
          if stat.directory? && !stat.symlink?
            walk.call(path)
          elsif stat.file? && !stat.symlink?
            bytes = File.binread(path)
            redacted = redact(bytes)
            File.binwrite(path, redacted) if redacted != bytes
            File.chmod(0o600, path)
            next if redacted == bytes
            @redactions << path.delete_prefix(@evidence_dir + "/")
          else
            @errors << "nonregular evidence entry: #{path.delete_prefix(@evidence_dir + '/')}"
            @status = "failed"
          end
        end
      end
      walk.call(@evidence_dir)
      @redactions.uniq!
    end

    # Replaces credential bytes without otherwise altering retained binary captures.
    def redact(value)
      bytes = value.to_s.b
      secret = @credential_value.to_s.b
      secret.empty? ? bytes : bytes.gsub(secret, "[REDACTED_H03_CREDENTIAL]".b)
    end

    # Returns valid UTF-8 for JSON strings while binary artifacts use redact directly.
    def redact_text(value)
      redact(value).force_encoding(Encoding::UTF_8).scrub
    end

    # Refuses symlink path components and requires a private regular file or directory.
    def assert_private_path(path, directory: false)
      prefix = @evidence_dir + "/"
      raise Error, "path escapes evidence root" unless path.start_with?(prefix)
      current = @evidence_dir
      raise Error, "unsafe evidence root" unless File.lstat(current).directory? && !File.symlink?(current)
      parts = path.delete_prefix(prefix).split("/", -1)
      raise Error, "unsafe evidence path" if parts.empty? || parts.any? { |part| part.empty? || %w[. ..].include?(part) }
      parts.each_with_index do |part, index|
        current = File.join(current, part)
        stat = File.lstat(current)
        raise Error, "symlink in evidence path" if stat.symlink?
        final = index == parts.length - 1
        if final
          valid = directory ? stat.directory? : stat.file?
          raise Error, "wrong evidence file type" unless valid
        else
          raise Error, "non-directory in evidence path" unless stat.directory?
        end
      end
      raise Error, "evidence realpath mismatch" unless File.realpath(path) == path
      path
    rescue SystemCallError
      raise Error, "missing or unsafe evidence path"
    end

    # Snapshots a tree without following symlinks; nonregular entries are explicit.
    def snapshot_tree(root)
      assert_private_path(root, directory: true)
      files = {}
      nonregular = []
      walk = lambda do |directory|
        Dir.children(directory).sort.each do |name|
          path = File.join(directory, name)
          relative = path.delete_prefix(root + "/")
          stat = File.lstat(path)
          if stat.directory? && !stat.symlink?
            walk.call(path)
          elsif stat.file? && !stat.symlink?
            files[relative] = { "bytes" => stat.size, "sha256" => Digest::SHA256.file(path).hexdigest,
                                "mode" => stat.mode & 0o777 }
          else
            nonregular << relative
          end
        end
      end
      walk.call(root)
      { "files" => files, "nonregular" => nonregular }
    end

    # Writes redacted pretty JSON as a mode-0600 evidence artifact.
    def write_json(name, value)
      path = File.join(@evidence_dir, name)
      File.binwrite(path, redact_text(JSON.pretty_generate(value) + "\n"))
      File.chmod(0o600, path)
    end

    # Expands only fixed path placeholders in the operator-approved argv template.
    def expand_path_placeholders(value)
      replacements = {
        "${evidence_dir}" => @evidence_dir, "${workspace}" => @workspace,
        "${vibe_home}" => @vibe_home, "${tmp_dir}" => @tmp_dir,
        "${export_dir}" => @export_dir, "${prompt_file}" => @prompt_file,
        "${system_prompt_file}" => @system_prompt_file, "${repository}" => @repository
      }
      replacements.reduce(value) { |text, (key, replacement)| text.gsub(key, replacement.to_s) }
    end

    # Validates a portable relative path and rejects unapproved context/credential families.
    def safe_relative(path)
      Validate.string(path, "repository relative path")
      parts = path.split("/", -1)
      valid = absolute?(path) == false && parts.all? { |part| !part.empty? && !%w[. ..].include?(part) }
      return approved_agents_md(path) if valid && path == "AGENTS.md" && @approved_agents_md_sha256
      forbidden = parts.any? do |part|
        down = part.downcase
        %w[.git .vibe .agents .env .envrc agents.md credentials credentials.json credentials.yml credentials.yaml
           secrets secrets.json secrets.yml secrets.yaml id_rsa id_dsa id_ecdsa id_ed25519].include?(down) ||
          down.start_with?(".env.") || %w[.pem .key .p12 .pfx].include?(File.extname(down))
      end
      raise Error, "unsafe repository path" unless valid && !forbidden
      path
    end

    # Returns the root instruction path only when its current bytes match the approval.
    def approved_agents_md(path)
      absolute = File.join(@repository, path)
      stat = File.lstat(absolute)
      unless stat.file? && !stat.symlink?
        raise Error, "approved AGENTS.md is not a regular nonsymlink file"
      end
      actual = Digest::SHA256.file(absolute).hexdigest
      raise Error, "approved AGENTS.md SHA-256 mismatch" unless actual == @approved_agents_md_sha256
      path
    end

    # Returns true only for an absolute path string.
    def absolute?(path)
      path.is_a?(String) && path.start_with?("/")
    end

    # Serializes the strict isolated Vibe config using JSON-compatible TOML strings.
    def config_toml
      scalars = {
        "strict_config" => true, "default_agent" => "default",
        "default_approval_policy" => "accept-edits", "active_model" => @model["alias"],
        "allowed_models" => [@model["name"]], "enabled_tools" => enabled_tools,
        "disabled_tools" => disabled_tools, "outside_workdir" => "deny",
        "enable_mcp" => false, "enable_connectors" => false, "enable_auto_approve" => false,
        "enable_subagents" => false, "enable_background_processes" => false, "headless_keep_processes" => false,
        "enable_update_checks" => false, "enable_notifications" => false,
        "enable_telemetry" => false, "enable_otel" => false, "enable_pr_monitoring" => false,
        "enable_model_catalog" => false, "enable_builtin_models" => false,
        "experimental_enable_remote_plugins" => false, "experimental_enable_registry_skills" => false,
        "experimental_enable_document_library_connector" => false,
        "experimental_enable_mistral_mcp_connector" => false, "experimental_enable_sandbox" => false,
        "experimental_shared_app_server" => false, "experimental_target_runtime" => false,
        "api_retry_max_elapsed_time" => 0.0, "api_stream_idle_timeout" => @limits["time_limit_seconds"],
        "api_timeout" => @limits["time_limit_seconds"], "output_limit_retries" => 0,
        "compaction_reasoning_limit_tokens" => 0,
        "agent_max_output_tokens" => @model["max_output_tokens"],
        "compaction_max_output_tokens" => @model["max_output_tokens"],
        "enable_file_autocomplete" => false, "file_watcher_for_autocomplete" => false
      }
      # With no native worker deadline, retain Vibe's own per-request defaults.
      # The external prototype still requires a finite deadline.
      lines = scalars.reject { |_key, value| value.nil? }.map { |key, value| "#{key} = #{toml(value)}" }
      lines += ["", "[experiments]", "enable = false", "",
                "[session_logging]", "enabled = true", "generate_titles = false",
                "save_dir = #{toml(File.join(@vibe_home, 'logs', 'session'))}", "",
                "[utility_models]", "title = #{toml(@model['alias'])}",
                "smart_approve = #{toml(@model['alias'])}", "prompt_suggestion = #{toml(@model['alias'])}", "",
                "[[providers]]", "name = \"mistral\"", "api_base = #{toml(@model['api_base'])}",
                "api_key_env_var = #{toml(@credential_env)}", "api_style = \"openai\"",
                "backend = \"generic\"", "emits_finish_reason = true", "credential_command = []", "",
                "[[models]]", "name = #{toml(@model['name'])}", "provider = \"mistral\"",
                "alias = #{toml(@model['alias'])}",
                "max_context_length = #{@model['max_context_length']}",
                "max_output_tokens = #{@model['max_output_tokens']}",
                "input_price = #{@model['input_price_per_million']}",
                "output_price = #{@model['output_price_per_million']}",
                "cached_input_price = #{@model['cached_input_price_per_million']}",
                "thinking = \"off\"", "thinking_levels = [\"off\"]", "supports_images = false", ""]
      enabled_tools.each do |tool|
        lines += ["[tools.#{tool}]", "permission = \"always\"", "outside_workdir = \"deny\"", ""]
      end
      denied_shell_tools.each do |tool|
        lines += ["[tools.#{tool}]", "permission = \"never\"", "outside_workdir = \"deny\"", ""]
      end
      lines.join("\n")
    end

    # Converts a scalar or array to TOML without invoking a shell or external parser.
    def toml(value)
      case value
      when String then JSON.generate(value)
      when Numeric then value.to_s
      when TrueClass, FalseClass then value.to_s
      when Array then "[#{value.map { |item| toml(item) }.join(', ')}]"
      else raise Error, "unsupported TOML value"
      end
    end
  end

  # Parses the small public CLI and returns its exit status without exiting on require.
  module CLI
    module_function

    # Runs `--authorization PATH --evidence-dir PATH [--execute]` with strict arguments.
    def run(arguments, env: ENV, out: $stdout, err: $stderr)
      options = { execute: false }
      until arguments.empty?
        flag = arguments.shift
        case flag
        when "--authorization", "--evidence-dir"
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
      unless options.key?("authorization") && options.key?("evidence_dir")
        raise Error, "usage: prototype.rb --authorization PATH --evidence-dir PATH [--execute]"
      end
      Launcher.new(authorization_path: options["authorization"], evidence_dir: options["evidence_dir"],
                   execute: options[:execute], env: env, out: out, err: err).run
    rescue StandardError => error
      err.puts "ERROR: #{error.class}: #{error.message}"
      2
    end
  end
end

exit VibeLauncher::CLI.run(ARGV) if $PROGRAM_NAME == __FILE__
