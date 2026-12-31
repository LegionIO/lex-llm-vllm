# frozen_string_literal: true

module Legion
  module Extensions
    module Llm
      module Vllm
        module Helpers
          # Metadata observation belongs to the fleet envelope helper, never to
          # the registered runner surface. The responder validates the payload.
          module FleetWorker
            class << self
              def payload_field(payload, key)
                return unless payload.is_a?(Hash)

                payload[key] || payload[key.to_s]
              end
            end
          end
        end
      end
    end
  end
end
