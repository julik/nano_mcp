# frozen_string_literal: true

require "test_helper"

# A tool asking the user, not the agent, through a form: the input_required round trip of
# 2026-07-28, where the client retries the call with the answer and our signed state
class ElicitationTest < Minitest::Test
  include MCPRequests

  SECRET = "s" * 48
  ELICITING = {"elicitation" => {"form" => {}}}.freeze

  def server_options = {mutations_permitted: true, secret: SECRET}

  def test_asks_with_a_form_and_finishes_on_the_retry
    ask(1)
    assert_equal 200, @status
    assert_equal "input_required", result["resultType"]
    refute result.key?("content")
    request = result.dig("inputRequests", "confirm")
    assert_equal "elicitation/create", request["method"]
    assert_equal "form", request.dig("params", "mode")
    assert_includes request.dig("params", "message"), "Cancel"
    assert_equal "object", request.dig("params", "requestedSchema", "type")
    assert_equal ["reason"], request.dig("params", "requestedSchema", "required")
    assert_equal "performing", @store.find(1).state, "nothing happens before the user answers"

    answer(1, result["requestState"], "accept", {"reason" => "duplicate", "notify_hero" => true})
    assert_equal "complete", result["resultType"]
    refute result["isError"]
    assert_equal "duplicate", result.dig("structuredContent", "reason")
    assert_equal true, result.dig("structuredContent", "hero_notified")
    assert_equal "canceled", @store.find(1).state
  end

  def test_defaults_from_the_schema_fill_in_the_answer
    ask(1)
    answer(1, result["requestState"], "accept", {"reason" => "duplicate"})
    assert_equal false, result.dig("structuredContent", "hero_notified")
  end

  def test_declining_or_cancelling_changes_nothing
    %w[decline cancel].each do |action|
      ask(1)
      answer(1, result["requestState"], action)
      assert_equal "complete", result["resultType"]
      assert_includes result.dig("content", 0, "text"), "not canceled"
      assert_equal "performing", @store.find(1).state
    end
  end

  def test_an_answer_that_does_not_fit_the_schema_is_asked_again
    ask(1)
    state = result["requestState"]
    [{}, {"reason" => ""}, {"reason" => "ok", "extra" => 1}, {"reason" => 12}].each do |content|
      answer(1, state, "accept", content)
      assert_equal "input_required", result["resultType"], content.inspect
    end
    answer(1, state, "shrug")
    assert_equal "input_required", result["resultType"]
    assert_equal "performing", @store.find(1).state
  end

  def test_answers_without_our_state_are_not_believed
    modern("tools/call", {:name => "cancel_workflow", :arguments => {id: 1},
      "inputResponses" => {"confirm" => {"action" => "accept", "content" => {"reason" => "forged"}}}}, capabilities: ELICITING)
    assert_equal "input_required", result["resultType"]
    assert_equal "performing", @store.find(1).state
  end

  def test_state_is_refused_when_tampered_with_or_reused_for_another_call
    ask(1)
    state = result["requestState"]
    data, signature = state.split(".")
    tampered = "#{data.reverse}.#{signature}"

    [tampered, "#{data}.", "garbage", ""].each do |bad|
      answer(1, bad, "accept", {"reason" => "x"})
      assert_equal(-32602, error["code"], bad)
      assert_includes error["message"], "requestState"
    end

    answer(4, state, "accept", {"reason" => "x"})
    assert_equal(-32602, error["code"], "the same state for other arguments")
    assert_equal "performing", @store.find(1).state
    assert_equal "ready", @store.find(4).state
  end

  def test_state_survives_reordered_arguments
    ask(1)
    state = result["requestState"]
    modern("tools/call", {:name => "cancel_workflow", :arguments => {"id" => 1}, "requestState" => state,
      "inputResponses" => {"confirm" => {"action" => "accept", "content" => {"reason" => "x"}}}}, capabilities: ELICITING)
    assert_equal "canceled", @store.find(1).state
  end

  def test_state_from_another_server_secret_is_refused
    ask(1)
    state = result["requestState"]
    @app = WorkflowsMCP.server(store: @store, token: TOKEN, mutations_permitted: true, secret: "o" * 48)
    answer(1, state, "accept", {"reason" => "x"})
    assert_equal(-32602, error["code"])
  end

  def test_state_is_bound_to_the_caller_and_expires
    state_module = NanoMCP.const_get(:RequestState)
    env = {"HTTP_AUTHORIZATION" => "Bearer #{TOKEN}"}
    issued = state_module.issue(SECRET, tool: "t", arguments: {"id" => 1}, env: env, request: {mode: "form", key: "k", schema: {}, state: {"a" => 1}}, now: 1000)

    assert_equal({"a" => 1}, state_module.verify(SECRET, issued, tool: "t", arguments: {"id" => 1}, env: env, now: 1001)["s"])
    assert_nil state_module.verify(SECRET, issued, tool: "t", arguments: {"id" => 1}, env: {"HTTP_AUTHORIZATION" => "Bearer someone-else"}, now: 1001)
    assert_nil state_module.verify(SECRET, issued, tool: "u", arguments: {"id" => 1}, env: env, now: 1001)
    assert_nil state_module.verify(SECRET, issued, tool: "t", arguments: {"id" => 1}, env: env, now: 1000 + 3600)
  end

  def test_the_tool_state_comes_back_on_the_retry
    ask(1)
    state = result["requestState"]
    @store.update_state(1, "paused")
    answer(1, state, "accept", {"reason" => "x"})
    assert result["isError"]
    assert_includes result.dig("content", 0, "text"), "went from performing to paused"
  end

  def test_a_client_without_the_capability_gets_an_error_it_can_relay
    call_tool("cancel_workflow", {id: 1})
    assert result["isError"]
    assert_includes result.dig("content", 0, "text"), "cannot ask"

    legacy("tools/call", {name: "cancel_workflow", arguments: {id: 1}})
    assert result["isError"]
    assert_equal "performing", @store.find(1).state
  end

  def test_an_empty_elicitation_capability_means_forms
    modern("tools/call", {name: "cancel_workflow", arguments: {id: 1}}, capabilities: {"elicitation" => {}})
    assert_equal "input_required", result["resultType"]

    modern("tools/call", {name: "cancel_workflow", arguments: {id: 1}}, capabilities: {"elicitation" => {"url" => {}}})
    assert result["isError"], "a client that only does URL mode cannot show a form"
  end

  def test_without_a_secret_nothing_can_elicit
    @app = WorkflowsMCP.server(store: @store, token: TOKEN, mutations_permitted: true, logger: Logger.new(@log))
    ask(1)
    assert result["isError"]
    assert_includes result.dig("content", 0, "text"), "cannot ask"
  end

  def test_a_tool_eliciting_anyway_on_a_server_without_a_secret_is_an_internal_error
    tool = Class.new(NanoMCP::Tool) do
      tool_name "asks_anyway"
      def call = NanoMCP::Result.elicit(:x, message: "?", schema: {properties: {}})
    end
    @app = NanoMCP::Server.new(name: "t", version: "1", tools: [tool], logger: Logger.new(@log)) { true }
    modern("tools/call", {name: "asks_anyway", arguments: {}}, capabilities: ELICITING)
    assert_equal(-32603, error["code"])
    assert_includes @log.string, "needs secret:"
  end

  def test_a_short_secret_is_refused
    assert_raises(ArgumentError) { NanoMCP::Server.new(name: "t", version: "1", tools: [], secret: "short") { true } }
  end

  def test_on_call_hears_that_the_call_is_waiting_for_the_user
    events = []
    @app = WorkflowsMCP.server(store: @store, token: TOKEN, mutations_permitted: true, secret: SECRET, on_call: ->(event) { events << event })
    ask(1)
    answer(1, result["requestState"], "decline")
    assert_equal [true, false], events.map { |event| event[:input_required] }
    assert_equal [false, false], events.map { |event| event[:error] }
  end

  BOTH_MODES = {"elicitation" => {"form" => {}, "url" => {}}}.freeze

  def test_url_mode_sends_the_user_away_and_finishes_once_they_have
    resume(2)
    assert_equal "input_required", result["resultType"]
    params = result.dig("inputRequests", "approve", "params")
    assert_equal "url", params["mode"]
    assert_match %r{\Ahttp://mcp\.example\.com/admin/approvals/\h{32}\z}, params["url"]
    refute params.key?("requestedSchema")
    approval_id = params["url"].split("/").last

    # Agreeing to go is not the same as having approved
    resume(2, state: result["requestState"], response: {"action" => "accept"})
    assert_equal "input_required", result["resultType"]
    assert_equal params["url"], result.dig("inputRequests", "approve", "params", "url"), "the same approval is asked for again"
    assert_includes result.dig("inputRequests", "approve", "params", "message"), "not given yet"
    assert_equal "paused", @store.find(2).state

    @store.decide_approval(approval_id, "approved")
    resume(2, state: result["requestState"], response: {"action" => "accept"})
    assert_equal "complete", result["resultType"]
    assert_equal "ready", result.dig("structuredContent", "state")
    assert_equal "ready", @store.find(2).state
  end

  def test_url_mode_declined_changes_nothing
    resume(2)
    resume(2, state: result["requestState"], response: {"action" => "decline"})
    assert_includes result.dig("content", 0, "text"), "stays paused"
    assert_equal "paused", @store.find(2).state
  end

  def test_url_mode_needs_the_url_capability
    [ELICITING, {"elicitation" => {}}].each do |capabilities|
      resume(2, capabilities: capabilities)
      assert result["isError"], capabilities.inspect
      assert_includes result.dig("content", 0, "text"), "cannot send the user there"
    end
  end

  def test_a_url_request_to_a_client_without_url_mode_is_an_error_result
    tool = Class.new(NanoMCP::Tool) do
      tool_name "sends_anyway"
      def call = NanoMCP::Result.elicit_url(:go, message: "Go", url: "https://example.com/flow/1")
    end
    @app = NanoMCP::Server.new(name: "t", version: "1", tools: [tool], secret: SECRET) { true }
    modern("tools/call", {name: "sends_anyway", arguments: {}}, capabilities: ELICITING)
    assert result["isError"]
    assert_includes result.dig("content", 0, "text"), "web page"
    refute_includes result.dig("content", 0, "text"), "example.com/flow", "the url stays out of the transcript"
  end

  def test_the_url_on_the_retry_is_the_one_we_signed_not_what_the_client_says
    tool = Class.new(NanoMCP::Tool) do
      tool_name "echo_url"
      def call
        answer = input_response(:go)
        return NanoMCP::Result.elicit_url(:go, message: "Go", url: "https://example.com/flow/1", state: {"flow" => 1}) unless answer
        NanoMCP::Result.json({url: answer.url, mode: answer.mode, content: answer.content, flow: request_state["flow"]})
      end
    end
    @app = NanoMCP::Server.new(name: "t", version: "1", tools: [tool], secret: SECRET) { true }
    modern("tools/call", {name: "echo_url", arguments: {}}, capabilities: BOTH_MODES)
    modern("tools/call", {:name => "echo_url", :arguments => {}, "requestState" => result["requestState"],
      "inputResponses" => {"go" => {"action" => "accept", "url" => "https://evil.example", "content" => {"a" => 1}}}}, capabilities: BOTH_MODES)
    assert_equal({"url" => "https://example.com/flow/1", "mode" => "url", "content" => nil, "flow" => 1}, result["structuredContent"])
  end

  def test_only_absolute_http_urls_can_be_handed_out
    ["javascript:alert(1)", "/admin/approvals/1", "ftp://example.com/x", ""].each do |url|
      assert_raises(ArgumentError, url) { NanoMCP::Result.elicit_url(:go, message: "Go", url: url) }
    end
    assert NanoMCP::Result.elicit_url(:go, message: "Go", url: "http://localhost:3000/x").input_required?
  end

  STREAM = {"HTTP_ACCEPT" => "application/json, text/event-stream"}.freeze

  def test_a_streamed_call_can_ask_and_finish_on_the_retry
    modern("tools/call", {name: "cancel_workflow", arguments: {id: 1}}, capabilities: ELICITING, headers: STREAM, meta: {"progressToken" => "p1"})
    assert_equal "text/event-stream", @headers["content-type"]
    asked = streamed_response.fetch("result")
    assert_equal "input_required", asked["resultType"]

    modern("tools/call", {:name => "cancel_workflow", :arguments => {id: 1}, "requestState" => asked["requestState"],
      "inputResponses" => {"confirm" => {"action" => "accept", "content" => {"reason" => "streamed"}}}},
      capabilities: ELICITING, headers: STREAM, meta: {"progressToken" => "p2"})
    assert_equal "complete", streamed_response.dig("result", "resultType")
    assert_equal "canceled", @store.find(1).state
  end

  def test_a_forged_state_on_a_streamed_call_is_refused_before_streaming
    modern("tools/call", {:name => "cancel_workflow", :arguments => {id: 1}, "requestState" => "forged.state",
      "inputResponses" => {"confirm" => {"action" => "accept", "content" => {"reason" => "x"}}}},
      capabilities: ELICITING, headers: STREAM, meta: {"progressToken" => "p1"})
    assert_equal "application/json", @headers["content-type"]
    assert_equal(-32602, error["code"])
    assert_equal "performing", @store.find(1).state
  end

  private

  # The last event of a streamed answer is the JSON-RPC response
  def streamed_response
    JSON.parse(@body.split("\n\n").last.delete_prefix("event: message\ndata: "))
  end

  def resume(id, capabilities: BOTH_MODES, state: nil, response: nil)
    params = {name: "resume_workflow", arguments: {id: id}}
    params["requestState"] = state if state
    params["inputResponses"] = {"approve" => response} if response
    modern("tools/call", params, capabilities: capabilities)
  end

  def ask(id)
    modern("tools/call", {name: "cancel_workflow", arguments: {id: id}}, capabilities: ELICITING)
  end

  def answer(id, state, action, content = nil)
    response = {"action" => action, "content" => content}.compact
    modern("tools/call", {:name => "cancel_workflow", :arguments => {id: id}, "requestState" => state,
      "inputResponses" => {"confirm" => response}}, capabilities: ELICITING)
  end
end
