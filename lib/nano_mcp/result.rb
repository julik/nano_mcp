# frozen_string_literal: true

module NanoMCP
  # What a tool returns from #call. Build one with {.text}, {.json}, {.error}, {.elicit} or {.elicit_url};
  # the server shapes it for whichever protocol revision the caller speaks.
  class Result
    # Prose for the agent to read.
    #
    # @param string [String]
    # @return [Result]
    def self.text(string)
      new(string.to_s, nil, false)
    end

    # Structured data. A current client gets it as `structuredContent`, with `summary`
    # in the text block next to it - or, without one, a line like "12 workflows in
    # structuredContent.". An older client gets the data serialized into the text block.
    #
    # @param value [Hash, Array, String, Numeric, true, false] anything JSON can represent
    # @param summary [String, nil] a line saying what came back
    # @return [Result]
    def self.json(value, summary: nil)
      raise ArgumentError, "Result.json needs a value, use Result.text for an empty answer" if value.nil?
      new((summary || summarize(value)).to_s, value, false)
    end

    # A refusal or failure the agent should read and act on. Same as raising ToolError.
    #
    # @param message [String]
    # @return [Result]
    def self.error(message)
      new(message.to_s, nil, true)
    end

    # Asks the user to fill in a form before the tool can finish. The client shows the form,
    # then calls the tool again with the same arguments, and on that call {Tool#input_response}
    # gives the answer and {Tool#request_state} gives back `state`. Check {Tool#elicitation?}
    # first: a client that cannot show forms gets an error result instead.
    #
    # The schema is the flat kind elicitation allows: an object whose properties are
    # strings, numbers, integers, booleans or enums. `state` is anything JSON can
    # represent, and comes back with string keys. The client can read it but not change it,
    # so it must hold nothing secret.
    #
    # @param key [String, Symbol] names the question, {Tool#input_response} takes it back
    # @param message [String] what the user is asked, shown above the form
    # @param schema [Hash] `properties` and `required`, as for an input schema
    # @param state [Object, nil] what the tool needs on the retry
    # @return [Result]
    def self.elicit(key, message:, schema:, state: nil)
      requested = JSON.parse(JSON.generate(schema))
      requested["type"] = "object"
      requested["properties"] ||= {}
      request = {mode: "form", key: key.to_s, message: message.to_s, schema: requested, state: JSON.parse(JSON.generate([state])).first}
      new("Waiting for the user to answer: #{message}", nil, false, Ractor.make_shareable(request))
    end

    # Sends the user to a page of yours, for what must not pass through the client or the agent:
    # a payment, a signature, a login somewhere else. The client asks the user's consent, opens
    # the page, and then calls the tool again, and there {Tool#input_response} has the `url` you
    # gave and {Tool#request_state} your `state:` - so you can look up the flow you started
    # and whether the user finished it. Accepting only means the user agreed to go there: if
    # the flow is not finished yet, return this again, with the same url.
    #
    # The url must not log anyone in or carry anything secret, and the page must check that
    # whoever opens it is the user the tool is working for.
    #
    # @param key [String, Symbol] names the question, {Tool#input_response} takes it back
    # @param message [String] why the user should go there
    # @param url [String] an absolute http(s) URL
    # @param state [Object, nil] what the tool needs on the retry, such as the flow's id
    # @return [Result]
    def self.elicit_url(key, message:, url:, state: nil)
      url = url.to_s
      raise ArgumentError, "url must be an absolute http(s) URL, got #{url.inspect}" unless %r{\Ahttps?://[^/\s]+}i.match?(url)
      request = {mode: "url", key: key.to_s, message: message.to_s, url: url, state: JSON.parse(JSON.generate([state])).first}
      new("Waiting for the user to finish at #{url}", nil, false, Ractor.make_shareable(request))
    end

    # The spec suggests repeating the data as JSON in the text block, but a client
    # asking for the current revision reads structuredContent, and a second copy of a
    # large answer just fills the agent's context window
    def self.summarize(value)
      count, noun = case value
      when Array then [value.length, "items"]
      when Hash then value.select { |_key, member| member.is_a?(Array) }.max_by { |_key, member| member.length }&.then { |key, member| [member.length, key] }
      end
      count ? "#{count} #{noun} in structuredContent." : "See structuredContent."
    end

    private_class_method :new, :summarize

    # @return [String, nil] the text, or the summary of a structured result
    attr_reader :text

    # @return [Object, nil] the structured value, nil for text and error results
    attr_reader :structured

    def initialize(text, structured, error, input_request = nil)
      @text = text
      @structured = structured
      @error = error
      @input_request = input_request
      freeze
    end

    # @return [Boolean] whether this asks the user something, see {.elicit}
    def input_required?
      !@input_request.nil?
    end

    attr_reader :input_request

    # @return [Boolean]
    def error?
      @error
    end
  end
end
