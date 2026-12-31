# frozen_string_literal: true

module Legion
  module Extensions
    module Llm
      module Vllm
        # Keep observed legacy vLLM metadata while shared code owns canonical
        # response parsing. This does not infer a request or provider identity.
        module ResponseMetadata
          def parse_completion_response(response)
            wire = response.body
            raise ArgumentError, "vllm.parse_response: expected a Hash completion body, got #{wire.class}" unless wire.is_a?(Hash)
            raise ArgumentError, 'vllm.parse_response: completion body carries no choices' unless wire['choices'].is_a?(Array)

            parsed = super
            message = (wire['choices'].first || {})['message'] || {}
            extra = {}
            reasoning = message['reasoning_content'] || message['reasoning']
            extra[:reasoning_content] = reasoning if reasoning
            usage = wire['usage']
            extra[:completion_tokens_details] = usage['completion_tokens_details'] if usage.is_a?(Hash) && usage['completion_tokens_details']
            extra.empty? ? parsed : parsed.with(metadata: parsed.metadata.merge(extra))
          end
        end
      end
    end
  end
end
