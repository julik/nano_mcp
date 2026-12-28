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
    issued = state_module.issue(SECRET, tool: "t", arguments: {"id" => 1}, env: env, key: "k", schema: {}, state: {"a" => 1}, now: 1000)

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

  private

  def ask(id)
    modern("tools/call", {name: "cancel_workflow", arguments: {id: id}}, capabilities: ELICITING)
  end

  def answer(id, state, action, content = nil)
    response = {"action" => action, "content" => content}.compact
    modern("tools/call", {:name => "cancel_workflow", :arguments => {id: id}, "requestState" => state,
      "inputResponses" => {"confirm" => response}}, capabilities: ELICITING)
  end
end
