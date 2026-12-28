# frozen_string_literal: true

# A small cousin of geneva_drive_admin's MCP server, over an in-memory store of
# workflows instead of a database. It exercises what the real ones need from nano_mcp:
# a token, a context per request, cursor pagination, prose and structured answers,
# mutations behind a gate that also changes what tools/list says, and progress.
#
# Run it with `rackup examples/config.ru` and point a client at http://localhost:9292/mcp
require "nano_mcp"
require "securerandom"
require "uri"

module WorkflowsMCP
  STATES = %w[ready performing paused finished canceled].freeze
  MAX_BATCH = 100

  Workflow = Struct.new(:id, :type, :state, :hero)

  class Store
    def initialize(workflows = [])
      @workflows = workflows.to_h { |workflow| [workflow.id, workflow] }
      @approvals = {}
      @mutex = Mutex.new
    end

    def self.seeded
      types = %w[InvoiceWorkflow OnboardingWorkflow]
      new((1..250).map { |id| Workflow.new(id: id, type: types[id % 2], state: STATES[id % 4], hero: "Account/#{id * 7}") })
    end

    def find(id) = @workflows[id]

    def where(type: nil, state: nil, before: nil)
      @workflows.values
        .select { |w| (type.nil? || w.type == type) && (state.nil? || w.state == state) && (before.nil? || w.id < before) }
        .sort_by { |w| -w.id }
    end

    def counts
      @workflows.values.group_by(&:type).transform_values { |ws| ws.map(&:state).tally }
    end

    def update_state(id, state)
      @mutex.synchronize { @workflows[id]&.state = state }
    end

    # An approval an operator gives on an admin page, where they are logged in. The id
    # only names it, so a url carrying one lets nobody in
    def request_approval(workflow_id)
      SecureRandom.hex(16).tap { |id| @mutex.synchronize { @approvals[id] = {workflow_id: workflow_id, status: "pending"} } }
    end

    def approval(id) = @approvals[id]

    def decide_approval(id, status)
      @mutex.synchronize { @approvals[id][:status] = status }
    end
  end

  # What every tool sees for one request
  Context = Struct.new(:store, :identity, :mutations_permitted, :base_url) do
    def workflow_url(id) = "#{base_url}/admin/workflows/#{id}"

    def approval_url(id) = "#{base_url}/admin/approvals/#{id}"
  end

  # The house base class, like GenevaDrive::Admin::MCP::Tool: the mutation gate lives
  # in one place, in #invoke, so no mutating tool can forget it
  class Tool < NanoMCP::Tool
    annotations readOnlyHint: true, openWorldHint: false

    def self.mutating(destructive: false)
      @mutating = true
      annotations(readOnlyHint: false, destructiveHint: destructive, idempotentHint: true, openWorldHint: false)
    end

    def self.mutating? = !!@mutating

    def self.descriptor(context)
      entry = super
      if mutating? && !context.mutations_permitted
        entry[:description] += "\n\nCURRENTLY DISABLED: mutations are turned off for you. Calling this will explain how to enable them."
      end
      entry
    end

    def invoke(arguments)
      if self.class.mutating? && !context.mutations_permitted
        return NanoMCP::Result.error("Refused: mutations are disabled on this server, so #{self.class.tool_name} did nothing. " \
          "An operator can enable them with WORKFLOWS_MCP_MUTATIONS=1.")
      end
      super
    end

    private

    def serialize(workflow)
      workflow.to_h.merge(admin_url: context.workflow_url(workflow.id))
    end

    def find!(id)
      context.store.find(id) || raise(NanoMCP::ToolError, "No workflow with id #{id}")
    end
  end

  module Tools
    class GetServerStatus < Tool
      tool_name "get_server_status"
      title "Server status"
      description "What this installation supports and whether you may mutate. Call this first."

      def call
        NanoMCP::Result.json({
          workflow_states: STATES,
          mutations_permitted: !!context.mutations_permitted,
          max_mutation_batch: MAX_BATCH,
          identity: context.identity
        })
      end
    end

    class GetWorkflowCounts < Tool
      tool_name "get_workflow_counts"
      title "Workflow counts"
      description "Workflow counts per type and state"

      def call
        NanoMCP::Result.json(context.store.counts, summary: "Counts per type and state in structuredContent.")
      end
    end

    class SearchWorkflows < Tool
      tool_name "search_workflows"
      title "Search workflows"
      description <<~TEXT
        Workflows newest first, filtered by type and state. Pass `next_cursor` back as
        `cursor` for the next page.
      TEXT
      input_schema(
        properties: {
          type: {type: "string", maxLength: 200, description: "Workflow class name"},
          state: {type: "string", enum: STATES},
          limit: {type: "integer", minimum: 1, maximum: 100, default: 20},
          cursor: {type: "string", maxLength: 64, description: "next_cursor from a previous page"}
        }
      )

      def call(limit:, type: nil, state: nil, cursor: nil)
        rows = context.store.where(type: type, state: state, before: decode_cursor(cursor))
        page = rows.first(limit)
        next_cursor = (rows.length > limit) ? [page.last.id.to_s].pack("m0") : nil
        NanoMCP::Result.json(
          {workflows: page.map { |w| serialize(w) }, next_cursor: next_cursor}.compact,
          summary: "#{page.length} workflows#{", more available (pass next_cursor)" if next_cursor}."
        )
      end

      private

      def decode_cursor(cursor)
        return nil if cursor.nil?
        decoded = cursor.unpack1("m0")
        raise ArgumentError unless /\A\d+\z/.match?(decoded)
        decoded.to_i
      rescue ArgumentError
        raise NanoMCP::ToolError, "Malformed cursor #{cursor.inspect}. Pass back next_cursor exactly, or omit it."
      end
    end

    class GetWorkflow < Tool
      tool_name "get_workflow"
      title "Get workflow"
      description "One workflow by id"
      input_schema properties: {id: {type: "integer", minimum: 1}}, required: ["id"]

      def call(id:)
        NanoMCP::Result.json(serialize(find!(id)))
      end
    end

    class WorkflowDocs < Tool
      tool_name "workflow_docs"
      title "Workflow concepts"
      description "Explains workflow states. Read this before drawing conclusions from a state."
      input_schema properties: {topic: {type: "string", enum: %w[states signals]}}, required: ["topic"]

      TOPICS = {
        "states" => "`paused` is a deliberate safety valve, not a crash. `ready` is idle between steps, and healthy.",
        "signals" => "A step waiting on a signal can sit in `waiting` indefinitely, and legitimately."
      }.freeze

      def call(topic:)
        NanoMCP::Result.text(TOPICS.fetch(topic))
      end
    end

    class PauseWorkflows < Tool
      tool_name "pause_workflows"
      title "Pause workflows"
      description "Pause workflows by id. Only `ready` and `performing` workflows can be paused."
      input_schema(
        properties: {
          workflow_ids: {type: "array", items: {type: "integer"}, minItems: 1, maxItems: MAX_BATCH},
          reason: {type: "string", maxLength: 500}
        },
        required: ["workflow_ids"]
      )
      mutating

      def call(workflow_ids:, reason: nil)
        ids = workflow_ids.uniq
        outcomes = ids.each_with_index.map do |id, index|
          progress(index, total: ids.length, message: "Pausing workflow #{id}")
          workflow = context.store.find(id)
          next {id: id, outcome: "not_found"} unless workflow
          next {id: id, outcome: "skipped", state: workflow.state} unless %w[ready performing].include?(workflow.state)
          context.store.update_state(id, "paused")
          {id: id, outcome: "paused", state: "paused"}
        end
        progress(ids.length, total: ids.length)
        paused = outcomes.count { |o| o[:outcome] == "paused" }
        NanoMCP::Result.json({paused: paused, outcomes: outcomes}, summary: "Paused #{paused} of #{outcomes.length}.")
      end
    end

    # Asks the user, not the agent, to confirm and give a reason: the agent can start
    # a cancellation but only a human can finish it
    class CancelWorkflow < Tool
      tool_name "cancel_workflow"
      title "Cancel workflow"
      description "Cancel one workflow. The user is asked to confirm in a form and say why."
      input_schema properties: {id: {type: "integer", minimum: 1}}, required: ["id"]
      mutating(destructive: true)

      # Deep-frozen, or a tool running in another Ractor cannot read it
      CONFIRMATION = Ractor.make_shareable({
        properties: {
          reason: {type: "string", title: "Why cancel it?", minLength: 1, maxLength: 200},
          notify_hero: {type: "boolean", title: "Tell the hero", default: false}
        },
        required: ["reason"]
      })

      def call(id:)
        workflow = find!(id)
        raise NanoMCP::ToolError, "Workflow #{id} is already canceled" if workflow.state == "canceled"
        raise NanoMCP::ToolError, "Cancelling needs the user's confirmation, and this client cannot ask for it. Cancel it in the admin." unless elicitation?

        answer = input_response(:confirm)
        if answer.nil?
          return NanoMCP::Result.elicit(:confirm, message: "Cancel #{workflow.type} #{id} (#{workflow.state}, for #{workflow.hero})?",
            schema: CONFIRMATION, state: {"state_when_asked" => workflow.state})
        end
        return NanoMCP::Result.text("Workflow #{id} was not canceled: the user said no.") unless answer.accepted?

        # It may have moved on while the form was open
        if request_state["state_when_asked"] != workflow.state
          raise NanoMCP::ToolError, "Workflow #{id} went from #{request_state["state_when_asked"]} to #{workflow.state} while the user was deciding. Ask again."
        end
        context.store.update_state(id, "canceled")
        NanoMCP::Result.json(serialize(workflow).merge(reason: answer.content[:reason], hero_notified: answer.content[:notify_hero]))
      end
    end

    # Sends the user to the admin to approve, rather than asking in a form: the admin knows
    # who is logged in, and the agent never sees the approval happen
    class ResumeWorkflow < Tool
      tool_name "resume_workflow"
      title "Resume workflow"
      description "Resume a paused workflow. An operator approves it in the admin, where the user is sent."
      input_schema properties: {id: {type: "integer", minimum: 1}}, required: ["id"]
      mutating

      def call(id:)
        workflow = find!(id)
        raise NanoMCP::ToolError, "Workflow #{id} is #{workflow.state}, only paused ones can be resumed" unless workflow.state == "paused"
        raise NanoMCP::ToolError, "Resuming needs an approval in the admin, and this client cannot send the user there. Approve it at #{context.workflow_url(id)}." unless elicitation?(:url)

        answer = input_response(:approve)
        if answer.nil?
          approval_id = context.store.request_approval(id)
          return NanoMCP::Result.elicit_url(:approve, message: "Approve resuming #{workflow.type} #{id} in the admin",
            url: context.approval_url(approval_id), state: {"approval" => approval_id})
        end
        return NanoMCP::Result.text("Workflow #{id} stays paused: the user did not go to approve it.") unless answer.accepted?

        approval = context.store.approval(request_state["approval"])
        case approval&.fetch(:status)
        when "approved"
          context.store.update_state(id, "ready")
          NanoMCP::Result.json(serialize(workflow))
        when "denied"
          NanoMCP::Result.text("Workflow #{id} stays paused: the operator denied it.")
        else
          # Going there is not finishing there. Same url again, so it is the same approval
          NanoMCP::Result.elicit_url(:approve, message: "The approval for workflow #{id} is not given yet. Finish it in the admin, then continue.",
            url: answer.url, state: request_state)
        end
      end
    end

    class Explode < Tool
      tool_name "explode"
      description "Always raises, for checking that internals stay out of the transcript"

      def call
        raise "secret row data"
      end
    end
  end

  # The admin page resume_workflow sends the user to, at /admin/approvals/:id. The id in
  # the url only names the approval: the page itself checks who is looking, with the
  # operator's own password, since the url passes through the client and the spec forbids
  # urls that let anyone in. A real admin would use its login session instead.
  class ApprovalPage
    def initialize(store:, password:)
      @store = store
      @password = password
    end

    def call(env)
      return [401, {"content-type" => "text/plain", "www-authenticate" => %(Basic realm="workflows admin")}, ["Log in as the operator"]] unless operator?(env)

      id = env["PATH_INFO"].to_s.delete_prefix("/")
      approval = @store.approval(id)
      return [404, {"content-type" => "text/plain"}, ["No such approval"]] unless approval

      if env["REQUEST_METHOD"] == "POST"
        decision = URI.decode_www_form(env["rack.input"].read).to_h["decision"]
        return [400, {"content-type" => "text/plain"}, ["Approve or deny"]] unless %w[approved denied].include?(decision)
        @store.decide_approval(id, decision) if approval[:status] == "pending"
      end
      [200, {"content-type" => "text/html"}, [page(id, @store.approval(id), @store.find(approval[:workflow_id]))]]
    end

    private

    def operator?(env)
      user_password = env["HTTP_AUTHORIZATION"].to_s[/\ABasic (.+)\z/, 1].to_s.unpack1("m").to_s
      NanoMCP.token_matches?(user_password.split(":", 2).last, @password)
    end

    def page(id, approval, workflow)
      action = (approval[:status] == "pending") ? <<~HTML : "<p>#{escape(approval[:status].capitalize)}. You can go back to your agent and tell it to continue.</p>"
        <form method="post">
          <button name="decision" value="approved">Approve</button>
          <button name="decision" value="denied">Deny</button>
        </form>
      HTML
      <<~HTML
        <!DOCTYPE html>
        <title>Resume workflow #{workflow.id}?</title>
        <h1>Resume #{escape(workflow.type)} #{workflow.id}?</h1>
        <p>An agent asked to resume it. It is #{escape(workflow.state)}, for #{escape(workflow.hero)}.</p>
        #{action}
      HTML
    end

    def escape(text) = text.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub('"', "&quot;")
  end

  INSTRUCTIONS = <<~TEXT
    This server exposes workflows. `paused` is a deliberate safety valve, not a crash.
    Call `get_server_status` first.
  TEXT

  TOOLS = [
    Tools::GetServerStatus,
    Tools::GetWorkflowCounts,
    Tools::SearchWorkflows,
    Tools::GetWorkflow,
    Tools::WorkflowDocs,
    Tools::PauseWorkflows,
    Tools::CancelWorkflow,
    Tools::ResumeWorkflow,
    Tools::Explode
  ].freeze

  # Cheap enough to build per request, which is how a host that reads its settings
  # at runtime would do it
  def self.server(store:, token:, mutations_permitted: false, logger: nil, allowed_origins: [], secret: nil, on_call: nil)
    NanoMCP::Server.new(
      name: "workflows",
      title: "Workflows example (#{ENV.fetch("RACK_ENV", "development")})",
      version: NanoMCP::VERSION,
      instructions: INSTRUCTIONS,
      tools: TOOLS,
      allowed_origins: allowed_origins,
      logger: logger,
      on_call: on_call,
      secret: secret
    ) do |env, meta|
      next nil unless NanoMCP.token_matches?(NanoMCP.bearer_token(env), token)
      scheme = env["HTTP_X_FORWARDED_PROTO"] || env["rack.url_scheme"]
      client = meta.dig("io.modelcontextprotocol/clientInfo", "name") || "unknown client"
      Context.new(store: store, identity: "token via #{client}", mutations_permitted: mutations_permitted, base_url: "#{scheme}://#{env["HTTP_HOST"] || env["SERVER_NAME"]}")
    end
  end
end
