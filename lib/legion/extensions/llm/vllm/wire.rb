# frozen_string_literal: true

require 'legion/extensions/llm/vllm/thinking'
require 'legion/extensions/llm/vllm/response_format'
require 'legion/extensions/llm/vllm/response_metadata'
require 'legion/extensions/llm/vllm/text_tools'

module Legion
  module Extensions
    module Llm
      module Vllm
        # Narrow vLLM refinements over the shared OpenAI-compatible codec.
        module Wire
          include Legion::Extensions::Llm::Vllm::Thinking
          include Legion::Extensions::Llm::Vllm::ResponseFormat
          include Legion::Extensions::Llm::Vllm::ResponseMetadata
          include Legion::Extensions::Llm::Vllm::TextTools

          def render_payload(messages, tools:, model:, stream:, schema:, thinking:, params:, tool_prefs:, **)
            payload = super(messages, tools: tools, model: model, stream: stream, schema: schema,
                                     thinking: thinking, params: params, tool_prefs: tool_prefs)
            apply_vllm_thinking(payload, thinking: thinking)
            payload
          end

          def stream_usage_supported?
            values = config.to_h if config.respond_to?(:to_h)
            return true unless values.is_a?(Hash)

            values[:stream_token_usage] != false && values['stream_token_usage'] != false
          end

          def stop_reason_map_additions
            { 'abort' => :error }
          end

          def build_chunk(data)
            if data['error']
              return Legion::Extensions::Llm::Canonical::Chunk.error_chunk(error: data['error'], request_id: data['id'])
            end

            parsed = super
            return parsed unless data['id']

            if parsed.is_a?(Array)
              parsed.map { |chunk| chunk.with(request_id: data['id']) }
            else
              parsed&.with(request_id: data['id'])
            end
          end
        end
      end
    end
  end
end
