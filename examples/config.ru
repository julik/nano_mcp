# frozen_string_literal: true

# rackup examples/config.ru, with WORKFLOWS_MCP_TOKEN set to 32 characters or more. Set
# WORKFLOWS_MCP_MUTATIONS=1 to let the agent change things, which cancel_workflow (asks
# with a form) and resume_workflow (sends you to the approval page) need, and
# WORKFLOWS_ADMIN_PASSWORD (32 characters or more) to log in to that page
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require_relative "workflows_mcp"
require "logger"
require "securerandom"

store = WorkflowsMCP::Store.seeded
server = WorkflowsMCP.server(
  store: store,
  token: ENV.fetch("WORKFLOWS_MCP_TOKEN"),
  mutations_permitted: ENV["WORKFLOWS_MCP_MUTATIONS"] == "1",
  # Signs what clients carry between a question and its answer. A fresh one per boot is
  # fine for one process; several processes would need to share it
  secret: ENV.fetch("WORKFLOWS_MCP_SECRET") { SecureRandom.hex(32) },
  logger: Logger.new($stderr)
)

map("/mcp") { run server }
map("/admin/approvals") { run WorkflowsMCP::ApprovalPage.new(store: store, password: ENV["WORKFLOWS_ADMIN_PASSWORD"]) }
