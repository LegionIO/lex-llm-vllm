# frozen_string_literal: true

module Legion
  module Extensions
    module Llm
      module Vllm
        # Preserve the native schema/Params precedence and add only vLLM's
        # required envelope name. Nested schema documents are never rewritten.
        module ResponseFormat
          def openai_response_format(schema)
            return nil unless schema

            type = schema[:type] || schema['type'] if schema.is_a?(Hash)
            if %w[text json_object json_schema].include?(type.to_s) || schema.is_a?(String)
              return openai_response_format_value(schema)
            end

            with_vllm_schema_name(super)
          end

          def openai_response_format_value(value)
            with_vllm_schema_name(super)
          end

          def with_vllm_schema_name(format)
            return format unless format.is_a?(Hash) && (format[:type] || format['type']).to_s == 'json_schema'

            key = format.key?(:json_schema) ? :json_schema : 'json_schema'
            definition = format[key]
            return format unless definition.is_a?(Hash)

            envelope = if definition.key?(:schema) || definition.key?('schema')
                         definition
                       else
                         { schema: definition }
                       end
            envelope = envelope.merge(name: 'response') unless envelope.key?(:name) || envelope.key?('name')
            format.merge(key => envelope)
          end
        end
      end
    end
  end
end
