# nano_mcp

A (slightly unhinged) library for building small MCPs.

> [!IMPORTANT]
> **This gem is for my own private use.** It is public so that my other gems can depend on it,
> not because I am looking to support it for anyone else. It sits underneath several of my
> gems and apps at once - a diamond dependency - and that comes with **strict
> backwards-compatibility constraints**:
>
> - The public API is the short list under [Public API](#public-api), and nothing else.
> - Within a major version that list only ever grows. Nothing on it gets renamed, removed or
>   changes meaning.
> - Anything not on the list - private constants, the log line format, error message wording -
>   can change in any release.
> - Feature requests that grow the surface will most likely be declined. Bug reports are welcome.
>
> If you need something bigger, use [the official Ruby SDK](https://github.com/modelcontextprotocol/ruby-sdk).

## What it is

A Rack app that serves [MCP](https://modelcontextprotocol.io) tools over Streamable HTTP, written
against the **stateless** revision of the spec, [2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28).
It has:

- no sessions, no GET stream - every request is one POST, and any process can serve it. The only
  SSE is a tool call's progress, streamed back as the answer to that one POST
- no runtime dependencies - not even Rack, only `json` and `openssl` from the standard library
- tools only - no resources, prompts or sampling. Tools can ask the user to fill in a form or
  send them to a page of yours ([elicitation](#asking-the-user)), the stateless way

Clients of revision 2025-11-25 and earlier open with `initialize` instead of putting the protocol
version in every request. They get answered the way they expect, from the same endpoint, but still
without a session.

## Installation

```ruby
gem "nano_mcp"
```

## Usage

A tool is a class with a name, a description, an input schema and a `#call`:

```ruby
class GetWorkflow < NanoMCP::Tool
  tool_name "get_workflow"
  title "Get workflow"
  description "One workflow by id, with its state and hero"
  input_schema properties: {id: {type: "integer", minimum: 1}}, required: ["id"]
  annotations readOnlyHint: true, openWorldHint: false

  def call(id:)
    workflow = context.store.find(id) or raise NanoMCP::ToolError, "No workflow with id #{id}"
    NanoMCP::Result.json(workflow.to_h)
  end
end
```

A server is a Rack app with a list of tools and a block that authenticates. The block gets the Rack
env and the request's `_meta`, and returns whatever your tools should see as `context`, or `nil` to
refuse with a 401:

```ruby
MCP_SERVER = NanoMCP::Server.new(
  name: "workflows",
  title: "Workflows on #{Rails.application.class.module_parent_name} (#{Rails.env})",
  version: MyGem::VERSION,
  instructions: "Read this before drawing conclusions: `paused` is not a crash...",
  tools: [GetWorkflow, SearchWorkflows],
  logger: Rails.logger
) do |env, meta|
  key = ApiToken.find_by(token: NanoMCP.bearer_token(env))
  next if key.nil? || key.expired?
  MyContext.new(user: key.user, client: meta.dig("io.modelcontextprotocol/clientInfo", "name"))
end
```

The context is how tools know who is calling: whatever the block returns is `context` in every tool
for that request, and nano_mcp never looks inside it. Copy into it anything from the request that
tools need. They don't see the Rack env themselves.

`_meta` is the hash as the client sent it, with string keys. A current client sends its name and
capabilities in it on every request. An older client sends them only once, in `initialize`, so for
its tool calls `_meta` is usually empty. A lambda taking only `env` works too.

Mount it:

```ruby
# config/routes.rb
mount MCP_SERVER => "/mcp"
```

or run it from a `config.ru`. See [examples/](examples) for a complete server, which the tests drive.

### Results

`#call` returns a `NanoMCP::Result`:

- `Result.text(string)` - prose
- `Result.json(value, summary: nil)` - structured data. A current client gets it as
  `structuredContent`, next to a text block holding `summary`, or a line like "12 workflows in
  structuredContent." if you gave none. An older client gets the JSON in the text block.

  The spec suggests repeating the data as JSON in the text block. We don't: a client on the
  current revision reads `structuredContent`, and a second copy of a large answer just fills the
  agent's context window.
- `Result.error(message)` - a refusal the agent should read. Raising `NanoMCP::ToolError` does the same.

Bad arguments come back as error results too, worded so an agent can fix its call. Any other
exception becomes a JSON-RPC internal error that names the exception class. The message stays in
your logs, since it may carry your data.

### Arguments

Arguments are checked against `input_schema` before `#call` sees them, and passed as keywords.
The checker handles the top level of the schema: `type`, `required`, `enum`, `minimum`, `maximum`,
`minLength`, `maxLength`, `minItems`, `maxItems`, `items` and `default`. Unknown arguments are
refused, and the schema sent to clients says `additionalProperties: false` to match. Integers sent
as strings are accepted, because agents do that. A number over `maximum` is clamped down to it rather than refused.

### Progress

A tool that takes a while can say how far along it is:

```ruby
def call(workflow_ids:)
  workflow_ids.each_with_index do |id, index|
    progress(index, total: workflow_ids.length, message: "Pausing workflow #{id}")
    # ...
  end
  progress(workflow_ids.length, total: workflow_ids.length)
  NanoMCP::Result.text("Paused them all")
end
```

`progress` must be a number, and so must `total` if you pass it. Each call becomes a
`notifications/progress` - but only if the client asked for it. That is when all of these hold:

- the request is a `tools/call`
- it carries `params._meta.progressToken`, a string or an integer
- its `Accept` header includes `text/event-stream`

Then the answer is a 200 with `content-type: text/event-stream`: the notifications as the tool sends
them, then the response as the last event, and the end. It is still stateless - no event ids, no
resuming. In every other case `#progress` does nothing and the answer is the usual JSON, so a tool
can call it unconditionally. Both eras get this, since older clients send `progressToken` the same way.

A `progress` not greater than the one sent before is dropped, since the spec says it only ever increases.

The tool runs on whatever thread your Rack server iterates the body on, and everything that can be
refused with a 4xx - authentication, the body, the headers, an unknown tool - is refused before the
stream starts. Nothing between the server and the client should buffer the body, so the stream goes
out with `cache-control: no-cache, no-store, no-transform` (which `Rack::Deflater` and compressing
proxies respect), `x-accel-buffering: no` (nginx, the Google load balancer) and a `last-modified` of
now (which stops `Rack::ETag` on Rack 2 from buffering it to hash it). It has no `content-length`, and
the body has no `to_ary`, so `Rack::ContentLength` leaves it alone. Other proxies may still need telling.

### Wrapping every tool

There are two hooks for house rules, both meant to be overridden in your own base class:

```ruby
class MyTool < NanoMCP::Tool
  # Every tool of ours unless it says otherwise - annotations are inherited
  annotations readOnlyHint: true, openWorldHint: false

  def self.mutating
    @mutating = true
    annotations readOnlyHint: false, destructiveHint: false, openWorldHint: false
  end

  def self.mutating? = !!@mutating

  # Around every call: permission gates, log tags, timeouts
  def invoke(arguments)
    if self.class.mutating? && !context.mutations_permitted?
      return NanoMCP::Result.error("Refused: mutations are disabled on this server")
    end
    Rails.logger.tagged("mcp_tool=#{self.class.tool_name}") { super }
  end

  # The tools/list entry, per caller
  def self.descriptor(context)
    entry = super
    entry[:description] += "\n\nDISABLED for you" if mutating? && !context.mutations_permitted?
    entry
  end
end

class PauseWorkflows < MyTool
  tool_name "pause_workflows"
  mutating
  # ...
end
```

### Ractors

A server works from non-main Ractors in two ways, and the test suite checks both.

**One server per Ractor.** Build it inside the Ractor, and anything goes: any block, any logger.

**One server shared by every Ractor**, which is what a Ractor-based Rack server loading a
`config.ru` would want. The server's own state is all frozen, so `Ractor.make_shareable` works on it
as long as the two things you hand it are shareable too:

- The block has to be a shareable proc. A block written in `config.ru` has the Rack builder as its
  `self`, which is not shareable, so create it with a `nil` self instead. It may only refer to
  shareable things, such as frozen constants.
- The logger has to be shareable or left out. A standard `Logger` is not, and freezing it breaks it.

```ruby
# Ruby 4.0
authenticate = Ractor.shareable_proc { |env, meta| ... }
# Ruby 3.2 and up
authenticate = nil.instance_eval { proc { |env, meta| ... } }

run Ractor.make_shareable(NanoMCP::Server.new(name: "workflows", version: "1", tools: TOOLS, &authenticate))
```

Tool classes store whatever you set on them as frozen copies, so they can be read from any Ractor.

### Things the server does not do for you

The server stays small by leaving these to the host:

- **Turning it off.** Wrap it: `->(env) { enabled? ? MCP_SERVER.call(env) : [404, {}, []] }`.
- **Pretending to be absent.** To answer 404 rather than 401 to a caller without a token, check the
  token in a wrapper like the one above.
- **Building the server from runtime settings.** Constructing one is cheap, so build it per request
  if its instructions or tools depend on configuration.
- **Logging arguments.** The log line per call has the tool, era, error flag, size and duration.
  Arguments are left out because they may carry secrets. For an audit trail, see `on_call` below.

### Auditing calls

Pass `on_call:` and it gets a frozen Hash after every tool call, including ones that raised:

```ruby
on_call: ->(event) do
  Rails.logger.info "mcp tool=#{event[:tool]} caller=#{event[:context].user.email} error=#{event[:error]}"
end
```

The keys are `tool`, `era` (`"modern"` or `"legacy"`), `context` (what your block returned),
`arguments` (as they came off the wire), `error`, `input_required`, `bytes` (of the response, nil if the tool
raised), `duration_ms` and `exception` (nil unless the tool raised). With an `on_call` the logger no longer gets a line per call, since yours replaces it.
An `on_call` that raises is logged and otherwise ignored. It runs after the tool, so it can't wrap the tool's own logging -
put log tags in `#invoke` for that.

### Asking the user

A tool can stop and have the client ask the user - not the agent - to fill in a form, for
things a human should decide: confirming a payment, checking what was read off a receipt. In the
current revision this needs no session. The tool returns `Result.elicit`, the client shows the
form and then calls the tool again with the same arguments plus the answer, and the tool picks up
where it left off:

```ruby
class CancelWorkflow < NanoMCP::Tool
  # Deep-frozen, or a tool running in another Ractor cannot read it
  CONFIRMATION = Ractor.make_shareable({properties: {reason: {type: "string", minLength: 1}}, required: ["reason"]})

  def call(id:)
    raise NanoMCP::ToolError, "This needs the user's confirmation; cancel it in the admin" unless elicitation?

    answer = input_response(:confirm)
    return NanoMCP::Result.elicit(:confirm, message: "Cancel workflow #{id}?", schema: CONFIRMATION, state: {"seen" => "ready"}) unless answer
    return NanoMCP::Result.text("The user said no") unless answer.accepted?

    request_state["seen"]     # => "ready", what you passed as state:
    answer.content[:reason]   # checked against CONFIRMATION, symbol keys
    # ...
  end
end
```

- The server needs `secret:` (at least `MINIMUM_TOKEN_LENGTH` characters, the same in every
  process). It signs what the client carries between the two calls: the question, its schema,
  your `state:`, the tool and its arguments, the caller's bearer token and an expiry an hour
  out. A retry whose state does not match all of these is refused with `-32602`.
- `state:` is signed, not encrypted: the client can read it. Keep secrets out of it, and keep
  it small, since it rides along in the request.
- `elicitation?` is true only for a client of the current revision that declares the
  `elicitation` capability for forms - which an empty `elicitation: {}` does. Others would need a streamed request in the middle of
  the call, which this server does not do, so give them another way: returning `Result.elicit`
  to them anyway gets them an error result saying the client cannot be asked.
- The schema is the flat kind elicitation allows - strings, numbers, integers, booleans, enums.
  An accepted answer is checked against it the way arguments are, defaults filled in, and one
  that does not fit counts as no answer, so the tool asks again.
- Answers to a question the signed state does not name are dropped, so an answer cannot be
  supplied without the question having been asked. It is still the client that reports what
  the user did: the guarantee is as good as the client's.
- One question per round. A tool that needs a second one asks it on the retry, carrying what it
  learned so far in `state:`.

#### Sending the user to a page

Some things should not go through the client or the agent at all: a payment, a signature, a
login with another service, approving an action where your app can see who is logged in. For
those, return `Result.elicit_url` instead. The client asks the user's consent, opens the page,
and retries the call. Nothing about what happened on the page comes back through the client -
the retry only says whether the user agreed to go - so your app records the flow's outcome
itself, and the tool looks it up:

```ruby
def call(id:)
  raise NanoMCP::ToolError, "Approve it in the admin: #{admin_url(id)}" unless elicitation?(:url)

  answer = input_response(:approve)
  unless answer
    approval = Approval.create!(workflow_id: id) # your record of the flow, with an unguessable id
    return NanoMCP::Result.elicit_url(:approve, message: "Approve resuming #{id}", url: approval_url(approval), state: {"approval" => approval.id})
  end
  return NanoMCP::Result.text("Not resumed") unless answer.accepted?

  approval = Approval.find(request_state["approval"])
  # Agreeing to go is not having finished: ask again, with the same url
  return NanoMCP::Result.elicit_url(:approve, message: "Not approved yet", url: answer.url, state: request_state) if approval.pending?
  # ...
end
```

- On the retry, `input_response(key).url` is the url the tool handed out, and `request_state`
  its state - both read back from what we signed, not from what the client says. That is how
  the tool finds its way back to the flow it started.
- The url must not log anyone in or carry anything secret: the spec forbids pre-authenticated
  URLs. Put an id of your flow in it, and have the page check that whoever opens it is the
  user the tool works for.
- `elicitation?(:url)` is true only when the client declares `elicitation: {url: {}}`. A client
  without it that gets `Result.elicit_url` anyway receives an error result without the url in
  it, since the url is meant for the user rather than the transcript. Give it your own fallback.
- `on_call` events have an `input_required` key, true when the call ended in a question.

## Public API

This is all of it. Everything else is private, whatever Ruby visibility it happens to have.

- `NanoMCP::VERSION`, `NanoMCP::PROTOCOL_VERSION`, `NanoMCP::MINIMUM_TOKEN_LENGTH`
- `NanoMCP.bearer_token(env)`, `NanoMCP.token_matches?(presented, configured)`
- `NanoMCP::Error`, `NanoMCP::ToolError`
- `NanoMCP::Tool`: class methods `tool_name`, `title`, `description`, `input_schema`, `annotations`,
  `descriptor(context)`. Instance methods `#initialize(context)`, `#context`, `#invoke(arguments)`, `#call(**)`,
  `#progress(progress, total: nil, message: nil)`, `#elicitation?(mode = :form)`, `#input_response(key)`, `#request_state`
- `NanoMCP::Result`: `.text`, `.json`, `.error`, `.elicit(key, message:, schema:, state:)`, `.elicit_url(key, message:, url:, state:)`,
  `#text`, `#structured`, `#error?`, `#input_required?`
- `NanoMCP::InputResponse`: `#action`, `#content`, `#mode`, `#url`, `#accepted?`, `#declined?`, `#cancelled?`
- `NanoMCP::Server`: `.new(name:, version:, tools:, title:, instructions:, allowed_origins:, logger:, on_call:, secret:, &authenticate)` and `#call(env)`.
  The block is called with `(env, meta)`

## Protocol behaviour

| | 2026-07-28 (`_meta` in every request) | 2025-11-25 and earlier (`initialize`) |
|-|-|-|
| Handshake | `server/discover`, optional | `initialize`, answered and forgotten |
| Version | checked on every request, 400 + `-32022` if unsupported | negotiated in `initialize` |
| `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name` | required, must match the body (400 + `-32020`) | ignored |
| Unknown method | 404 + `-32601` | 200 + `-32601` |
| `ping` | gone | `{}` |
| Results | `resultType: "complete"`, `ttlMs`/`cacheScope` on lists | plain |
| Structured results | `structuredContent` plus a text block | JSON in a text block |
| `Result.elicit`, `Result.elicit_url` | `resultType: "input_required"`, answered on the retry | an error result: the client cannot be asked |

In both eras:

- GET, DELETE and other verbs get a 405.
- No session id is ever issued.
- A notification gets an empty 202.
- A `tools/call` with a `progressToken` from a client that accepts `text/event-stream` gets its
  progress and its response as an event stream. Everything else is answered with JSON.
- Batches are refused.
- A request with an `Origin` header is refused with a 403 unless that origin is in
  `allowed_origins`. MCP clients don't send `Origin`, browsers do. Comparing it against the
  server's own host would not help: after a DNS rebind, the attacker's page sends its own name in both.
- Bodies over 1MB get a 413. Responses over 1MB are truncated, with a note saying so.

## Development

```
bundle install
bundle exec rake          # tests and standard
WORKFLOWS_MCP_TOKEN=$(ruby -rsecurerandom -e 'puts SecureRandom.hex(32)') rackup examples/config.ru
```

To try both kinds of asking the user, let the example mutate and give its approval page a password:

```
export WORKFLOWS_MCP_TOKEN=$(ruby -rsecurerandom -e 'puts SecureRandom.hex(32)')
export WORKFLOWS_ADMIN_PASSWORD=$(ruby -rsecurerandom -e 'puts SecureRandom.hex(16)')
WORKFLOWS_MCP_MUTATIONS=1 rackup examples/config.ru
```

Then, from a client that declares elicitation, ask the agent to cancel workflow 1: `cancel_workflow`
asks you for a reason in a form. Ask it to resume workflow 2, which is paused: `resume_workflow`
sends you to `/admin/approvals/...`, where you log in with any user name and the password and
approve or deny. Until you do, continuing in the client brings the same page back.

## License

MIT
