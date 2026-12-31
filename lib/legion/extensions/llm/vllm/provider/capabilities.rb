# frozen_string_literal: true

require 'legion/extensions/llm/vllm/provider'

module Legion
  module Extensions
    module Llm
      module Vllm
        class Provider
          module Capabilities
            class << self
              # The one model-type predicate, shared with the discovery runner's
              # build_offering_draft. The catalog path hands string-keyed wire
              # hashes; the discovery path hands symbol-keyed JSON — both shapes
              # resolve here.
              def embedding_model?(model)
                data = model.is_a?(Hash) ? model : {}
                type = data[:type] || data['type']
                model_caps = data[:capabilities] || data['capabilities']
                type.to_s == 'embedding' ||
                  (model_caps.is_a?(Array) && model_caps.include?('embedding'))
              end

              def chat?(model) = !embedding_model?(model)
              def streaming?(model) = !embedding_model?(model)
              def vision?(_model) = false
              def functions?(_model) = false
              def embeddings?(model) = embedding_model?(model)

              def critical_capabilities_for(model)
                [
                  ('streaming' if streaming?(model)),
                  ('function_calling' if functions?(model)),
                  ('vision' if vision?(model)),
                  ('embeddings' if embeddings?(model))
                ].compact
              end
            end
          end

        end
      end
    end
  end
end
