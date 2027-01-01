# frozen_string_literal: true

require "json"

# Synthetic Vibe 3.2.9 history, raw harness deltas and CLI warnings. No run data.
module ToolEvidence
  POLICY = File.binread(File.join(__dir__, "denied_tool.json")).freeze
  OUTSIDE = 'Access denied: /outside/file is outside the working directory, and outside_workdir = "deny" ' \
            "forbids access there. Do not retry this path or work around the restriction; use paths inside the " \
            "working directory. Only the user can open access, by allowlisting the path or changing outside_workdir " \
            "in the Vibe configuration."
  CALLBACK = "Tool execution denied by approval callback"
  HEADLESS = "needs approval, which a headless run cannot give"

  # Returns a fresh discovery effect for the requested local search mode.
  def self.discovery(mode)
    title = "Searching for relevant tools"
    { "type" => "effect", "generationStatus" => "completed", "title" => title,
      "detail" => { "kind" => "tool", "toolName" => "search_tool_functions", "input" => { "mode" => mode },
                    "display" => { "summary" => title }, "mcpApp" => nil },
      "state" => { "status" => "completed", "outputText" => "", "durationMs" => 0.0,
                   "decision" => nil, "approvalType" => nil, "approvalSource" => nil,
                   "output" => { "mode" => mode, "toolCount" => 2, "connectorNoticeCount" => 0 },
                   "display" => { "success" => true, "verb" => "Searched", "message" => "for relevant tools",
                                  "approvalNote" => nil, "warnings" => [], "suffix" => "" } } }
  end

  # Derives a command refusal and warning from the existing policy fixture.
  # Malformed fixture data raises a JSON error or KeyError.
  def self.denial(message)
    effect = JSON.parse(POLICY).fetch("effect")
    if message == OUTSIDE
      effect["detail"]["input"]["command"] = "cat /outside/file"
      effect["detail"]["display"]["summary"] = "bash: cat /outside/file"
    end
    state = effect.fetch("state")
    [state["error"], state["output"]["error"], state["display"]].each { |part| part["message"] = message }
    if message == CALLBACK
      [state, state["output"]["_meta"]["approval"]].each do |approval|
        approval.merge!("approvalType" => "ask", "approvalSource" => "user")
      end
    end
    reason = message == CALLBACK ? HEADLESS : message
    [effect, { "source" => "file_system.bash", "message" => "Tool call denied: file_system.bash (#{reason})" }]
  end

  # Returns the two discovery entries and repeated refusal counts from the task.
  def self.attempt
    pairs = Array.new(7) { denial(OUTSIDE) } + Array.new(18) { denial(CALLBACK) }
    effects = [discovery("best_match"), discovery("details")] + pairs.map(&:first)
    effects.each_with_index { |effect, index| effect["id"] = "effect-#{index}" }
    [effects, pairs.map(&:last)]
  end

  # Returns the earlier journal representation before public display defaults
  # and shell projection. Invalid synthetic effects raise KeyError.
  def self.journal(effects)
    effects.each_with_index.map do |effect, index|
      state = effect.fetch("state").except("durationMs")
      state["display"] = state.fetch("display").except("warnings", "approvalNote", "suffix")
      if state["status"] == "failed"
        state.delete("outputText")
        state["display"].delete("verb")
      else
        state = state.except("decision", "approvalType", "approvalSource")
      end
      detail = effect.fetch("detail").except("mcpApp").merge("kind" => "tool")
      detail["display"] = { "summary" => effect["title"] }
      entry = effect.merge("state" => state, "detail" => detail)
      { "type" => "projection_delta", "sequence" => 291 + 4 * index,
        "payload" => { "delta" => [{ "op" => "append_entry", "entry" => entry }] } }
    end
  end
end
