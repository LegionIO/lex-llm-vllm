# frozen_string_literal: true

require 'legion/extensions/llm'
require 'legion/extensions/llm/provider/open_ai_compatible'
require 'legion/extensions/llm/stop_reason_mapping'
require 'legion/extensions/llm/utils'
require 'legion/extensions/llm/vllm/wire'
require 'legion/json'
require 'legion/logging'

module Legion
  module Extensions
    module Llm
      module Vllm
        # Existing standalone Canonical Request / provider-wire API. The same
        # native codec used by Provider owns formatting and canonical parsing.
        class Translator
          include Legion::Logging::Helper
          include Legion::Extensions::Llm::StopReasonMapping
          include Legion::Extensions::Llm::Provider::OpenAICompatible
          include Legion::Extensions::Llm::Vllm::Wire

          attr_reader :config

          def initialize(config: nil, **)
            @config = config
          end

          def render_request(request)
            unless request.is_a?(Legion::Extensions::Llm::Canonical::Request)
              raise ArgumentError, 'vllm.render_request: expected Canonical::Request'
            end

            model = request.metadata[:model] || request.metadata['model']
            raise ArgumentError, 'vllm.render_request: routing must select a model' if model.nil? || model.to_s.strip.empty?

            choice = request.tool_choice
            choice = choice.fetch(:name) { choice.fetch('name') } if choice.is_a?(Hash)
            prefs = { choice: choice } if choice
            wire = render_payload(request.messages, tools: request.tools, model: model, stream: request.stream,
                                                    schema: nil, thinking: request.thinking, params: request.params, tool_prefs: prefs)
            wire[:messages].unshift({ role: 'system', content: openai_content(request.system) }) unless request.system.nil?
            wire
          end

          # The native stateless codec expects this existing Provider accessor.
          # It is a projection of Canonical Params, never a configured default.
          def maybe_normalize_temperature(params)
            params&.temperature
          end

          def parse_response(wire)
            parse_completion(wire: wire, request: nil)
          end

          def parse_completion(wire:, request:, **)
            body = Legion::Extensions::Llm::Utils.deep_stringify_keys(wire)
            parsed = parse_completion_response(Faraday::Response.new(body: body))
            refine_text_tools(response: parsed, request: request)
          rescue StandardError => e
            handle_exception(e, level: :error, handled: false, operation: 'vllm.translator.parse_response')
            raise
          end

          def parse_chunk(raw)
            return nil if raw.nil? || (raw.is_a?(String) && (raw == '[DONE]' || raw.strip.empty?))

            data = raw.is_a?(Hash) ? raw : Legion::JSON.load(raw)
            data = Legion::Extensions::Llm::Utils.deep_stringify_keys(data)
            unless data.is_a?(Hash) && (data.key?('choices') || data.key?('usage') || data.key?('error'))
              raise ArgumentError, 'vllm.parse_chunk: expected a provider-wire chunk'
            end

            build_chunk(data)
          rescue StandardError => e
            handle_exception(e, level: :error, handled: false, operation: 'vllm.translator.parse_chunk')
            raise
          end

          def capabilities
            {
              provider: 'vllm', wire_format: 'openai_compatible', tool_calls_as_text: true,
              forced_tool_choice: true, thinking_tags: %w[think thinking],
              stop_reason_map: stop_reason_map.merge(stop_reason_map_additions), streaming_token_usage: true
            }.freeze
          end
        end
      end
    end
  end
end
