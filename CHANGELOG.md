# Changelog

## Unreleased

- Tools can ask the user to fill in a form, the 2026-07-28 way: return `Result.elicit`, and read the
  answer on the client's retry with `Tool#input_response` and `Tool#request_state`. `Tool#elicitation?`
  says whether the caller can be asked. The server signs the state it hands the client with the new
  `secret:`, binding it to the tool, its arguments, the bearer token and an expiry.
- Tools can also send the user to a page of the host's with `Result.elicit_url`, for what should not
  pass through the client: payments, signatures, approvals. On the retry `InputResponse#url` and
  `Tool#request_state` lead the tool back to the flow it started. `Tool#elicitation?` takes the mode.
- `on_call` events have an `input_required` key.

## 0.3.0

- `Tool#progress` sends `notifications/progress` while a tool runs. A `tools/call` carrying a
  `progressToken` from a client that accepts `text/event-stream` is answered as an event stream:
  the progress, then the response. Anything else is answered exactly as before, and `#progress`
  does nothing.

## 0.2.0

- `Result.json` without a `summary:` now puts a line like "12 workflows in structuredContent."
  in the text block for current clients, rather than the data again as JSON. This changes what
  an existing call sends, which the compatibility rules in the README say we don't do - but both
  apps using nano_mcp were working around the old behaviour, so it changes now rather than never.
- `Server.new` takes `on_call:`, which hears about every tool call, for audit logging.
- `Tool.annotations` set on a base class apply to its subclasses.

## 0.1.0

Initial release, extracted from the MCP servers in geneva_drive_admin and Comptoir.

- `NanoMCP::Server`, a Rack app serving tools over stateless Streamable HTTP per MCP revision 2026-07-28,
  which also answers clients of 2025-11-25 and earlier
- `NanoMCP::Tool` and `NanoMCP::Result` for writing tools, with argument checking against the input schema
- `NanoMCP.bearer_token` and `NanoMCP.token_matches?` for token authentication
- Servers and tools work from non-main Ractors, and a server can be made shareable between them
