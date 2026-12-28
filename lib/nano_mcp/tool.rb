# frozen_string_literal: true

module NanoMCP
  # Base class for tools. A tool is a name, a description an agent picks it by,
  # an input schema, and a #call returning a Result.
  #
  #   class GetWorkflow < NanoMCP::Tool
  #     tool_name "get_workflow"
  #     description "One workflow by id"
  #     input_schema properties: {id: {type: "integer"}}, required: ["id"]
  #     annotations readOnlyHint: true
  #
  #     def call(id:)
  #       NanoMCP::Result.json(context.store.find(id))
  #     end
  #   end
  #
  # A tool is instantiated once per call, with whatever the server's authentication
  # block returned as its context.
  class Tool
    EMPTY_JSON_SCHEMA = Ractor.make_shareable({"type" => "object", "properties" => {}, "additionalProperties" => false})
    private_constant :EMPTY_JSON_SCHEMA

    # Everything set on the class is stored as a deep-frozen copy and nothing is computed
    # lazily, because other Ractors can only read a class's instance variables if they are shareable
    class << self
      # @param value [String] the name agents call the tool by, `[A-Za-z0-9_.-]{1,128}`
      def tool_name(value = nil)
        @tool_name = -value.to_s if value
        @tool_name
      end

      # @param value [String] a human-readable name for client UIs
      def title(value = nil)
        @title = -value.to_s if value
        @title
      end

      # @param value [String] what the tool does, written for the agent choosing it
      def description(value = nil)
        @description = -value.to_s.strip if value
        @description
      end

      # JSON Schema for the arguments, keys as symbols or strings. Only the top-level
      # `properties` and `required` are given meaning by the validator, and arguments
      # not in `properties` are always refused - `additionalProperties` is forced to
      # false to say so.
      #
      # @param value [Hash]
      def input_schema(value = nil)
        if value
          @input_schema = Ractor.make_shareable(value, copy: true)
          schema = JSON.parse(JSON.generate(value))
          schema["type"] = "object"
          schema["properties"] ||= {}
          schema["additionalProperties"] = false
          @json_schema = Ractor.make_shareable(schema)
        end
        @input_schema || EMPTY_JSON_SCHEMA
      end

      # Behaviour hints for the client, passed through verbatim. Use the spec's names:
      # `readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`. Set on a
      # base class, they apply to its subclasses until one sets its own.
      #
      # @param value [Hash]
      def annotations(value = nil)
        @annotations = Ractor.make_shareable(value, copy: true) if value
        @annotations || (superclass.annotations unless superclass == Tool)
      end

      # The `tools/list` entry for this tool. Override it (calling super) to vary the
      # entry with the caller, for example to say a tool is disabled for them.
      #
      # @param context [Object] what the server's authentication block returned
      # @return [Hash]
      def descriptor(context)
        {
          name: tool_name,
          title: title,
          description: description.to_s,
          inputSchema: json_schema,
          annotations: annotations
        }.compact
      end

      private

      def json_schema
        @json_schema || EMPTY_JSON_SCHEMA
      end
    end

    # @return [Object] what the server's authentication block returned
    attr_reader :context

    def initialize(context)
      @context = context
      @elicitation_modes = [].freeze
      @input_responses = {}.freeze
      @request_state = nil
    end

    # Whether the caller can be asked: with a form ({Result.elicit}) or by being sent to a
    # page ({Result.elicit_url}). Only a client of the current revision that declares the
    # `elicitation` capability for that mode can.
    #
    # @param mode [Symbol, String] :form or :url
    # @return [Boolean]
    def elicitation?(mode = :form)
      @elicitation_modes.include?(mode.to_s)
    end

    # The user's answer to the question named `key`, when this call is the retry that
    # carries it. Nil on the first call, and when the answer did not fit the schema.
    #
    # @param key [String, Symbol]
    # @return [InputResponse, nil]
    def input_response(key)
      @input_responses[key.to_s]
    end

    # The `state:` given to {Result.elicit}, back on the retry, with string keys. Nil on
    # the first call.
    #
    # @return [Object, nil]
    attr_reader :request_state

    # Validates the arguments and calls #call with them as keywords. This is the
    # seam for wrapping every tool of yours at once - a permission check, log tags,
    # a timeout: override it in your own base class and call super.
    #
    # @param arguments [Hash, nil] as they came off the wire
    # @return [Result]
    def invoke(arguments)
      call(**Arguments.validate!(arguments, self.class.send(:json_schema)))
    end

    # Implement this. Receives the validated arguments as keywords; ones the caller
    # left out and that have no `default` are not passed at all.
    #
    # @return [Result]
    def call(**)
      raise NotImplementedError, "#{self.class} must implement #call"
    end

    # Tells the client how far along the call is, as a `notifications/progress`. It only
    # goes out when the client asked for progress and accepts an event stream - otherwise
    # it does nothing, so a tool can always call it. A `progress` not greater than the one
    # sent before is dropped, since the spec wants it to only ever increase.
    #
    # @param progress [Numeric] how much is done so far
    # @param total [Numeric, nil] how much there is to do, if known
    # @param message [String, nil] what is happening, for a human
    # @return [nil]
    def progress(progress, total: nil, message: nil)
      raise ArgumentError, "progress must be a number, got #{progress.inspect}" unless progress.is_a?(Numeric)
      raise ArgumentError, "total must be a number, got #{total.inspect}" unless total.nil? || total.is_a?(Numeric)
      @progress_stream&.progress(progress, total, message&.to_s)
      nil
    end

    private

    def stream_progress_to(stream)
      @progress_stream = stream
    end

    # Set by the server before #invoke, so a host's #initialize override needs no new arguments
    def enter_round(elicitation_modes:, input_responses:, request_state:)
      @elicitation_modes = elicitation_modes.freeze
      @input_responses = input_responses.freeze
      @request_state = request_state
    end
  end
end
