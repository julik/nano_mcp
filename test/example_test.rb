# frozen_string_literal: true

require "test_helper"
require "rack/builder"

# examples/config.ru as someone trying it would run it: both ways of asking the user, end
# to end, including the approval page that resume_workflow sends them to
class ExampleTest < Minitest::Test
  include MCPRequests

  PASSWORD = "p" * 32
  ELICITING = {"elicitation" => {"form" => {}, "url" => {}}}.freeze

  def setup
    super
    @env = {"WORKFLOWS_MCP_TOKEN" => TOKEN, "WORKFLOWS_MCP_MUTATIONS" => "1", "WORKFLOWS_ADMIN_PASSWORD" => PASSWORD}
    @previous = @env.to_h { |key, _| [key, ENV[key]] }
    ENV.update(@env)
    built = Rack::Builder.parse_file(File.expand_path("../examples/config.ru", __dir__))
    @app = built.is_a?(Array) ? built.first : built
  end

  def teardown
    ENV.update(@previous)
  end

  def test_cancel_asks_for_a_reason_in_a_form
    ask("cancel_workflow", 1)
    assert_equal "form", result.dig("inputRequests", "confirm", "params", "mode")

    answer("cancel_workflow", 1, "confirm", {"action" => "accept", "content" => {"reason" => "tried the example"}})
    assert_equal "tried the example", result.dig("structuredContent", "reason")
    assert_equal "canceled", result.dig("structuredContent", "state")
  end

  def test_resume_sends_the_operator_to_the_approval_page
    ask("resume_workflow", 2)
    url = result.dig("inputRequests", "approve", "params", "url")
    assert_match %r{\Ahttp://mcp\.example\.com/admin/approvals/\h{32}\z}, url
    path = URI(url).path

    assert_equal 401, page(:get, path), "the url alone lets nobody in"
    assert_equal 401, page(:get, path, password: "wrong" * 8)
    assert_equal 404, page(:get, "/admin/approvals/nope", password: PASSWORD)
    assert_equal 200, page(:get, path, password: PASSWORD)
    assert_includes @page, "Resume InvoiceWorkflow 2?"
    assert_includes @page, "Approve"

    answer("resume_workflow", 2, "approve", {"action" => "accept"})
    assert_equal url, result.dig("inputRequests", "approve", "params", "url"), "not approved yet, so asked again"

    assert_equal 400, page(:post, path, password: PASSWORD, form: "decision=maybe")
    assert_equal 200, page(:post, path, password: PASSWORD, form: "decision=approved")
    assert_includes @page, "Approved"
    page(:post, path, password: PASSWORD, form: "decision=denied")
    assert_includes @page, "Approved", "a decision stands"

    answer("resume_workflow", 2, "approve", {"action" => "accept"})
    assert_equal "complete", result["resultType"]
    assert_equal "ready", result.dig("structuredContent", "state")
  end

  def test_the_approval_page_is_closed_without_a_password
    ENV["WORKFLOWS_ADMIN_PASSWORD"] = nil
    built = Rack::Builder.parse_file(File.expand_path("../examples/config.ru", __dir__))
    @app = built.is_a?(Array) ? built.first : built
    ask("resume_workflow", 2)
    path = URI(result.dig("inputRequests", "approve", "params", "url")).path
    assert_equal 401, page(:get, path, password: "")
  end

  private

  def ask(tool, id)
    modern("tools/call", {name: tool, arguments: {id: id}}, capabilities: ELICITING)
    @request_state = result.fetch("requestState")
  end

  def answer(tool, id, key, response)
    modern("tools/call", {:name => tool, :arguments => {id: id}, "requestState" => @request_state,
                          "inputResponses" => {key => response}}, capabilities: ELICITING)
    @request_state = result["requestState"]
  end

  def page(method, path, password: nil, form: nil)
    headers = {:method => method.to_s.upcase, :input => form.to_s, "CONTENT_TYPE" => "application/x-www-form-urlencoded"}
    headers["HTTP_AUTHORIZATION"] = "Basic #{["operator:#{password}"].pack("m0")}" if password
    status, _headers, body = @app.call(Rack::MockRequest.env_for("http://mcp.example.com#{path}", headers))
    @page = body.each.to_a.join
    status
  end
end
