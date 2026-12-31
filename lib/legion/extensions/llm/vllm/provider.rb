# frozen_string_literal: true

require 'legion/extensions/llm'
require 'legion/logging'
require 'legion/extensions/llm/vllm/translator'
require 'legion/extensions/llm/vllm/wire'
require 'legion/extensions/llm/vllm/provider_management_methods'

module Legion
  module Extensions
    module Llm
      module Vllm
        class Provider < Legion::Extensions::Llm::Provider
          include Legion::Extensions::Llm::Provider::OpenAICompatible
          include Legion::Logging::Helper
          include Legion::Extensions::Llm::Vllm::ProviderManagementMethods
          include Legion::Extensions::Llm::Vllm::Wire

          class << self
            def slug = 'vllm'
            def local? = false
            def default_transport = :http
            def default_tier = :direct
            def configuration_options = %i[vllm_api_base vllm_api_key]
            # V6: an explicit endpoint is what makes a vLLM instance
            # executable — construction fails without it (the base
            # ensure_configured! / configured? contract), and there is no
            # localhost or sibling-endpoint fallback anywhere.
            def configuration_requirements = %i[vllm_api_base]
            def capabilities = Legion::Extensions::Llm::Vllm::Provider::Capabilities
          end

          def sync_response(connection, payload, additional_headers = {})
            parsed = super
            result = refine_text_tools(response: parsed, request: payload)
            log.debug { "vLLM completion parsed model=#{result.model} stop_reason=#{result.stop_reason} tool_calls=#{result.tool_calls.size}" }
            result
          end

          def translator
            @translator ||= Legion::Extensions::Llm::Vllm::Translator.new(config: config)
          end

          # V6: the instance's OWN explicit endpoint only. The gem-template
          # instances.default fallback is deleted — an instance with no
          # resolvable endpoint is unexecutable, exactly as the discovery
          # path already treats it (skip; never claim at localhost or a
          # sibling instance's endpoint).
          def api_base
            base = config.vllm_api_base
            if base.nil? || base.to_s.strip.empty?
              raise Legion::Extensions::Llm::ConfigurationError,
                    'vllm instance has no vllm_api_base — an instance without an explicit endpoint is unexecutable'
            end

            normalize_url(base)
          end

          def headers
            hdrs = identity_headers
            token = config.vllm_api_key
            hdrs['Authorization'] = "Bearer #{token}" unless token.nil? || token.to_s.empty?
            hdrs
          end

          def health_url = '/health'
          def version_url = '/version'
          def reset_prefix_cache_url = '/reset_prefix_cache'
          def reset_mm_cache_url = '/reset_mm_cache'
          def sleep_url = '/sleep'
          def wake_up_url = '/wake_up'

          def health(live: false, **)
            log.info { "checking health live=#{live} at #{api_base}#{health_url}" }
            super(live: live)
          end
        end
      end
    end
  end
end

require 'legion/extensions/llm/vllm/provider/capabilities'
