require 'net/http'

module TrackerChat
  class OpenAiClient
    class Unavailable < StandardError; end
    class Rejected < Unavailable; end

    ENDPOINT = URI('https://api.openai.com/v1/responses').freeze
    MODEL = 'gpt-6.1-terra'.freeze
    INPUT_RATE = 1
    OUTPUT_RATE = 5
    FRAMING_TOKENS = 1024
    FAILURE_MESSAGES = {
      '401' => 'OpenAI rejected the configured API key.',
      '403' => 'The OpenAI project does not have access to this model.',
      '404' => 'The configured OpenAI model is unavailable to this project.',
      '429' => 'OpenAI is limiting requests or the API project has insufficient credits.'
    }.freeze
    REJECTION_MESSAGES = {
      'insufficient_quota' => 'OpenAI reports insufficient API quota. Check the API project billing and available credits.',
      'credit_balance_exhausted' => 'The OpenAI API organization has no available credits.',
      'organization_usage_limit_exceeded' => 'The OpenAI organization has reached its approved API usage limit.',
      'organization_spend_limit_exceeded' => 'The OpenAI organization has reached its spending limit.',
      'project_spend_limit_exceeded' => 'The OpenAI project has reached its spending limit.',
      'api_key_spend_limit_exceeded' => 'The OpenAI API key has reached its spending limit.',
      'rate_limit_exceeded' => 'OpenAI reports a rate limit for this project. Wait a moment before trying again.',
      'slow_down' => 'OpenAI is throttling requests. Wait a moment before trying again.',
      'invalid_api_key' => 'OpenAI rejected the configured API key.',
      'model_not_found' => 'The configured OpenAI model is unavailable to this project.'
    }.freeze

    def self.configured?
      ENV['OPENAI_API_KEY'].present?
    end

    def self.local_only?
      Rails.env.development? && ENV['TRACKER_CHAT_LOCAL_ONLY'] == '1'
    end

    def self.reservation_cost(maximum_input_tokens, maximum_output_tokens)
      2 * ((maximum_input_tokens * INPUT_RATE) + (maximum_output_tokens * OUTPUT_RATE))
    end

    def complete(instructions:, input:, max_output_tokens:, schema: nil)
      payload = { model: MODEL, instructions:, input:, store: false, max_output_tokens:,
                  service_tier: 'default', reasoning: { effort: 'none' } }
      payload[:text] = { format: { type: 'json_schema', name: 'tracker_report', strict: true, schema: } } if schema
      response_text(budgeted_request(payload))
    rescue KeyError, TypeError, ArgumentError, JSON::ParserError, Net::ProtocolError, SocketError,
           SystemCallError, IOError, OpenSSL::SSL::SSLError, Timeout::Error => e
      # Keep the reservation on ambiguous failures; the remote request might already have completed.
      Rails.logger.warn("Tracker reporting API failure (#{e.class.name})")
      raise Unavailable, 'The OpenAI request could not be completed. Please try again.'
    end

    private

    def budgeted_request(payload)
      max_output_tokens = payload.fetch(:max_output_tokens)
      # The serialized request size plus framing headroom conservatively bounds short text and schema input.
      maximum_input = JSON.generate(payload).bytesize + FRAMING_TOKENS
      reserved = self.class.reservation_cost(maximum_input, max_output_tokens)
      budget = TrackerChatBudget.reserve!(reserved)

      response = request(payload)
      settle_usage(budget, reserved, response.fetch('usage'), maximum_input, max_output_tokens)
      response
    rescue Rejected
      budget.settle!(reserved, 0)
      raise
    end

    def response_text(response)
      raise Unavailable, 'OpenAI did not complete the request.' unless response['status'] == 'completed'

      text = response.fetch('output').select { |item| item['type'] == 'message' }.flat_map do |item|
        item.fetch('content').filter_map { |part| part['text'] if part['type'] == 'output_text' }
      end.join(' ').strip
      raise Unavailable, 'OpenAI returned no report content.' if text.blank?

      text
    end

    def settle_usage(budget, reserved, usage, maximum_input, maximum_output)
      input = usage.fetch('input_tokens')
      output = usage.fetch('output_tokens')
      unless input.is_a?(Integer) && input.between?(0, maximum_input) && output.is_a?(Integer) && output.between?(0, maximum_output)
        budget.settle!(reserved, [reserved, TrackerChatBudget.limit].max)
        raise Unavailable, 'OpenAI reported unexpected usage.'
      end

      budget.settle!(reserved, (input * INPUT_RATE) + (output * OUTPUT_RATE))
    end

    def request(payload)
      request = Net::HTTP::Post.new(ENDPOINT)
      request['Authorization'] = "Bearer #{ENV.fetch('OPENAI_API_KEY').strip}"
      request['Content-Type'] = 'application/json'
      request.body = JSON.generate(payload)
      response = connection.request(request)
      handle_failure(response) unless response.is_a?(Net::HTTPSuccess)

      JSON.parse(response.body)
    end

    def connection
      http = Net::HTTP.new(ENDPOINT.host, ENDPOINT.port)
      http.use_ssl = true
      http.open_timeout = 5
      http.read_timeout = 30
      http.write_timeout = 5
      http.max_retries = 0
      http
    end

    def handle_failure(response)
      error = provider_error(response)
      code = error['code']
      code = 'insufficient_quota' if response.code == '429' && error['type'] == 'insufficient_quota' && !REJECTION_MESSAGES.key?(code)
      if REJECTION_MESSAGES.key?(code) && %w[401 403 404 429].include?(response.code)
        Rails.logger.warn("Tracker reporting API rejected the request (#{response.code}, #{code})")
        raise Rejected, REJECTION_MESSAGES.fetch(code)
      end

      Rails.logger.warn("Tracker reporting API returned HTTP #{response.code}")
      raise Unavailable, FAILURE_MESSAGES.fetch(response.code, 'The OpenAI service could not complete this request.')
    end

    def provider_error(response)
      data = JSON.parse(response.body)
      error = data['error'] if data.is_a?(Hash)
      error.is_a?(Hash) ? error : {}
    rescue JSON::ParserError
      {}
    end
  end
end
