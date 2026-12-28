# frozen_string_literal: true

module NanoMCP
  # What the user did when a tool asked with {Result.elicit} or {Result.elicit_url}, as the
  # client reported it on the retry. Read it with {Tool#input_response}.
  #
  # `content` is only there for an accepted form, already checked against the schema the
  # tool asked with and keyed by symbols, like tool arguments. An accepted answer that
  # does not fit the schema never gets this far: the tool sees no answer, and asks again.
  class InputResponse
    ACTIONS = %w[accept decline cancel].freeze
    private_constant :ACTIONS

    # @return [String] "accept", "decline" or "cancel"
    attr_reader :action

    # @return [Hash, nil] the submitted form, symbol keys, nil unless an accepted form
    attr_reader :content

    # @return [String] "form" or "url", as the tool asked
    attr_reader :mode

    # @return [String, nil] for a URL request, the url the tool gave - from our own signed state, not the client
    attr_reader :url

    def initialize(action, content, mode: "form", url: nil)
      raise ArgumentError, "Unknown elicitation action #{action.inspect}" unless ACTIONS.include?(action)
      @action = -action
      @mode = -mode
      @url = url&.then { -_1 }
      @content = (action == "accept" && mode == "form") ? Ractor.make_shareable(content.to_h, copy: true) : nil
      freeze
    end

    # @return [Boolean] the user submitted the form, or agreed to go to the url - which does not
    #   mean they finished there
    def accepted? = action == "accept"

    # @return [Boolean] the user refused
    def declined? = action == "decline"

    # @return [Boolean] the user dismissed the form without choosing
    def cancelled? = action == "cancel"
  end
end
