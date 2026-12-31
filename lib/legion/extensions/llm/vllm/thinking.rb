# frozen_string_literal: true

require 'legion/extensions/llm/canonical'
require 'legion/extensions/llm/settings_cascade'

module Legion
  module Extensions
    module Llm
      module Vllm
        # Only the vLLM thinking dialect; canonical intent/budget is supplied.
        module Thinking
          def apply_vllm_thinking(payload, thinking:, **)
            return unless thinking.is_a?(Legion::Extensions::Llm::Canonical::Thinking::Config)

            unless thinking.enabled
              payload[:chat_template_kwargs] = { enable_thinking: false }
              return
            end

            kwargs = { enable_thinking: true }
            budget = thinking.resolved_budget
            if budget&.positive?
              instance = config.to_h if config.respond_to?(:to_h)
              model = payload.fetch(:model)
              selected = Legion::Extensions::Llm::SettingsCascade.model_scope(instance, model)
              dialect = Legion::Extensions::Llm::SettingsCascade.lookup(selected, :provider_capabilities)
              if Legion::Extensions::Llm::SettingsCascade.lookup(dialect, :thinking_token_budget) == true
                payload[:thinking_token_budget] = budget
              else
                kwargs[:thinking_budget] = budget
              end
            end
            payload[:chat_template_kwargs] = kwargs
            log.debug { "vLLM thinking rendered budget=#{budget.inspect} sampler_budget=#{payload.key?(:thinking_token_budget)}" }
          end

          # vLLM uses its template/sampling controls, not OpenAI reasoning_effort.
          def openai_reasoning_effort(_thinking)
            nil
          end
        end
      end
    end
  end
end
