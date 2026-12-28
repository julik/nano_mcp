# frozen_string_literal: true

module NanoMCP
  # The `requestState` of an input_required result: what the server needs to trust the
  # retry, signed so that the client can carry it but not change it. Not encrypted - the
  # client can read it, so tools must not put secrets in their state.
  #
  # It binds the answer to the tool, to the arguments as they were when the question was
  # asked, and to the bearer token that asked, and it expires.
  module RequestState
    VERSION = 1
    TTL_SECONDS = 3600

    module_function

    def issue(secret, tool:, arguments:, env:, request:, now: Time.now.to_i)
      payload = {
        "v" => VERSION,
        "t" => tool,
        "a" => digest(canonical(arguments)),
        "p" => principal(env),
        "x" => now + TTL_SECONDS,
        "m" => request[:mode],
        "k" => request[:key],
        "q" => request[:schema],
        "u" => request[:url],
        "s" => request[:state]
      }.compact
      data = encode(JSON.generate(payload))
      "#{data}.#{encode(mac(secret, data))}"
    end

    # The payload, or nil when the state was not issued by us for exactly this call, or has expired
    def verify(secret, token, tool:, arguments:, env:, now: Time.now.to_i)
      data, signature = token.to_s.split(".", 2)
      return nil if data.nil? || signature.nil?
      return nil unless OpenSSL.fixed_length_secure_compare(OpenSSL::Digest.digest("SHA256", mac(secret, data)), OpenSSL::Digest.digest("SHA256", decode(signature)))

      payload = JSON.parse(decode(data))
      return nil unless payload.is_a?(Hash) && payload["v"] == VERSION
      return nil unless payload["t"] == tool && payload["a"] == digest(canonical(arguments)) && payload["p"] == principal(env)
      return nil unless payload["x"].is_a?(Integer) && payload["x"] > now
      payload
    rescue JSON::ParserError, ArgumentError
      nil
    end

    def principal(env) = digest(NanoMCP.bearer_token(env).to_s)

    # The same arguments in a different key order are the same call
    def canonical(value)
      case value
      when Hash then value.map { |key, member| [key.to_s, canonical(member)] }.sort_by(&:first).to_h
      when Array then value.map { |member| canonical(member) }
      else value
      end
    end

    def digest(value) = encode(OpenSSL::Digest.digest("SHA256", value.is_a?(String) ? value : JSON.generate(value)))

    def mac(secret, data) = OpenSSL::HMAC.digest("SHA256", secret, data)

    def encode(bytes) = [bytes].pack("m0").tr("+/", "-_").delete("=")

    def decode(string)
      padded = string.tr("-_", "+/")
      padded += "=" * (-padded.length % 4)
      padded.unpack1("m0")
    end
  end
  private_constant :RequestState
end
