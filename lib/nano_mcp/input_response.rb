# frozen_string_literal: true

module NanoMCP
  # What the user did with a form a tool asked for with {Result.elicit}, as the client
  # reported it on the retry. Read it with {Tool#input_response}.
  #
  # `content` is only there for an accepted form, already checked against the schema the
  # tool asked with and keyed by symbols, like tool arguments. An accepted answer that
  # does not fit the schema never gets this far: the tool sees no answer, and asks again.
  class InputResponse
    ACTIONS = %w[accept decline cancel].freeze
    private_constant :ACTIONS

    # @return [String] "accept", "decline" or "cancel"
    attr_reader :action

    # @return [Hash, nil] the submitted form, symbol keys, nil unless accepted
    attr_reader :content

    def initialize(action, content)
      raise ArgumentError, "Unknown elicitation action #{action.inspect}" unless ACTIONS.include?(action)
      @action = -action
      @content = (action == "accept") ? Ractor.make_shareable(content.to_h, copy: true) : nil
      freeze
    end

    # @return [Boolean] the user submitted the form
    def accepted? = action == "accept"

    # @return [Boolean] the user refused
    def declined? = action == "decline"

    # @return [Boolean] the user dismissed the form without choosing
    def cancelled? = action == "cancel"
  end
end
