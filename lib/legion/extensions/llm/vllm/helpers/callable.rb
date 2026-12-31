# frozen_string_literal: true

require 'legion/extensions/llm/routing/provider_outcome'
require 'legion/extensions/llm/fleet/callable_params'
require 'legion/extensions/llm/vllm/provider'

module Legion
  module Extensions
    module Llm
      module Vllm
        module Helpers
          # Callable wrapper for a vLLM provider instance. Implements the
          # `disconnect` and `normalize_dispatch_error(error:)` contracts required
          # by Inventory::CallableHandle and Routing::ProviderOutcome, plus the
          # fleet dispatch operations the coordinator invokes (chat, stream_chat,
          # embed, count_tokens). Each dispatch delegates to a per-instance
          # Vllm::Provider built lazily from the instance config; provider and
          # Faraday errors are NOT rescued here so the coordinator's
          # normalize_dispatch_error can classify them.
          class Callable
            include Legion::Logging::Helper

            include Legion::Extensions::Llm::Fleet::CallableParams

            def initialize(instance_cfg:, **)
              @instance_cfg = instance_cfg
              @disconnected = false
              @inference_calls = 0
            end

            def call_count
              @inference_calls
            end

            def disconnected?
              @disconnected
            end

            def disconnect(**)
              @disconnected = true
              @provider&.disconnect
              log.debug { '[vllm][callable] disconnected' }
            end

            # ── Fleet dispatch operations ──────────────────────────────────────

            # 0.8.0 callable contract: chat/stream_chat take the canonical
            # messages positionally (the fleet dispatch and the conformance kit
            # both call `callable.chat(messages, model:, ...)`); count_tokens
            # and embed keep their keyword forms.
            def chat(messages, model:, **rest)
              log.debug { "[vllm][callable] action=chat model=#{model}" }
              record_inference
              # Canonical boundary (N x N law): pipeline dispatch delivers
              # Canonical::Message objects only. Hash/legacy shapes are the
              # bypass class — reject loudly, never coerce.
              validate_dispatch_options!(rest)
              provider.chat(messages, model: model, **completion_kwargs(**rest))
            end

            def stream_chat(messages, model:, **rest, &)
              log.debug { "[vllm][callable] action=stream_chat model=#{model}" }
              record_inference
              validate_dispatch_options!(rest)
              provider.stream_chat(messages, model: model, **completion_kwargs(**rest), &)
            end

            def embed(text:, model:, **rest)
              log.debug { "[vllm][callable] action=embed model=#{model}" }
              record_inference
              validate_dispatch_options!(rest)
              named, params = split_fleet_kwargs(options: rest, named_keys: %i[dimensions headers])
              provider.embed(text: text, model: model, params: params.to_h, **named)
            end

            def count_tokens(messages:, model:, **rest)
              log.debug { "[vllm][callable] action=count_tokens model=#{model}" }
              record_inference
              validate_dispatch_options!(rest)
              _named, params = split_fleet_kwargs(options: rest, named_keys: [])
              provider.count_tokens(messages: messages, model: model, params: params.to_h)
            end

            # V5: the reason is the bounded exception CLASS name (the base
            # contract) — never the message, which embeds endpoint URLs and
            # provider error bodies that must not reach shared state. The
            # kind override stays: vLLM's explicit offline body phrases are
            # stronger evidence than a raw status (the base law that raw 503
            # alone never manufactures unavailability is preserved).
            def normalize_dispatch_error(error:, **)
              raise error if error.is_a?(ArgumentError) || error.is_a?(NameError) ||
                             error.is_a?(TypeError) || error.is_a?(NotImplementedError)

              native = provider.normalize_dispatch_error(error: error)
              return native unless error.is_a?(Legion::Extensions::Llm::ServiceUnavailableError) || error.is_a?(Faraday::ServerError)

              status = dispatch_error_status(error: error)
              body = dispatch_error_body(error: error)
              return native.with(kind: :instance_unavailable) if explicit_vllm_offline?(status: status, body: body)
              return native.with(kind: :model_not_ready) if explicit_vllm_model_not_ready?(status: status, body: body)

              native
            end

            def record_inference
              @inference_calls += 1
            end

            def provider
              @provider ||= Legion::Extensions::Llm::Vllm::Provider.new(@instance_cfg)
            end

            # The withdrawn execution option cannot be silently folded into
            # model metadata by the shared request-parameter boundary.
            def validate_dispatch_options!(options)
              raise ArgumentError, 'unsupported execution option: submit_once' if options.key?(:submit_once)
            end

            # Read the HTTP status off a dispatch error whether its response is a
            # plain Hash, a Faraday::Response, or a Faraday::Env. Real Faraday
            # errors carry a Faraday::Env (a Struct, NOT a Hash), so a legacy
            # `error.response.is_a?(Hash)` gate would never fire in production.
            def dispatch_error_status(error:, **)
              return error.response_status if error.respond_to?(:response_status) && !error.response_status.nil?

              response = error.response if error.respond_to?(:response)
              return response.status if response.respond_to?(:status) && !response.status.nil?

              response[:status] if response.respond_to?(:[]) && !response[:status].nil?
            end

            def dispatch_error_body(error:, **)
              return error.response_body.to_s if error.respond_to?(:response_body) && !error.response_body.nil?

              response = error.response if error.respond_to?(:response)
              return response.body.to_s if response.respond_to?(:body) && !response.body.nil?

              response[:body].to_s if response.respond_to?(:[]) && !response[:body].nil?
            end

            # A provider model-loading signal remains a request-local outcome.
            def explicit_vllm_model_not_ready?(status:, body:, **)
              status == 503 && (
                body.to_s.downcase.include?('model not ready') ||
                body.to_s.downcase.include?('model is still loading')
              )
            end

            # An explicit flat vLLM service-offline body (never just HTTP 503
            # alone). connection_failure, timeout, overload, 429, and generic 5xx
            # are request-local per §8 and must not map to instance_unavailable.
            def explicit_vllm_offline?(status:, body:, **)
              status == 503 && (
                body.to_s.downcase.include?('instance not available') ||
                body.to_s.downcase.include?('server is going offline') ||
                body.to_s.downcase.include?('service unavailable, server offline')
              )
            end
          end
        end
      end
    end
  end
end
