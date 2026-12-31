# frozen_string_literal: true

require 'legion/extensions/llm/responses/tool_arguments'
require 'legion/json'

module Legion
  module Extensions
    module Llm
      module Vllm
        module TextTools
          def refine_text_tools(response:, request:, **)
            return response unless response.tool_calls.empty?

            offered = offered_text_tools(request: request) if request
            calls = synthesize_tool_calls_from_content(response.text, offered: offered)
            calls.empty? ? response : response.with(tool_calls: calls)
          end

          def offered_text_tools(request:, **)
            choice = request[:tool_choice]
            format = request[:response_format]
            format = format[:type] || format['type'] if format.is_a?(Hash)
            return [] if choice == 'none' || %w[json_object json_schema].include?(format.to_s)

            names = Array(request[:tools]).map { |tool| tool.fetch(:function).fetch(:name) }
            choice.is_a?(Hash) ? names & [choice.dig(:function, :name)] : names
          end

          def synthesize_tool_calls_from_content(content, offered:, **)
            return [] if offered && offered.empty?
            return [] unless content.is_a?(String) && !content.empty?

            # Search prose only when the whole answer was not JSON. Never
            # reinterpret a nested field after rejecting the outer object.
            calls = try_parse_tool_calls_from_text(content, offered: offered) if content.lstrip.start_with?('{', '[',
                                                                                                            '"')
            return calls if calls

            json_match = content.match(/\{[^{}]*(?:tool|function|name|arguments)[^{}]*\}/m)
            return [] unless json_match

            try_parse_tool_calls_from_text(json_match[0], offered: offered) || []
          end

          def try_parse_tool_calls_from_text(text, offered:, **)
            parsed = Legion::JSON.load(text)
            return [] unless parsed.is_a?(Hash)

            name = parsed[:name] || parsed[:function_name]
            return [] if name.nil? || name.to_s.empty? || (offered && !offered.include?(name))

            [Legion::Extensions::Llm::Canonical::ToolCall.build(name: name.to_s, arguments: resolve_tool_args(parsed))]
          rescue Legion::JSON::ParseError => e
            handle_exception(
              e.exception('vLLM text is not a complete JSON value'),
              level: :warn, operation: 'vllm.translator.text_tool_parse'
            )
            nil
          end

          # V4: unparseable arguments fail the call — the same strict
          # policy as the structured sync path (ToolArguments.parse!).
          # The rescued-into-fabricated-{} policy is deleted: an
          # empty-argument tool execution is worse than a loud failure.
          def resolve_tool_args(parsed)
            raw = parsed[:arguments] || parsed[:parameters] || parsed[:input] || {}
            return raw if raw.is_a?(Hash)

            Legion::Extensions::Llm::Responses::ToolArguments.parse!(raw)
          end
        end

      end
    end
  end
end
