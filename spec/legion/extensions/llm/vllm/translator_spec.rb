# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require_relative '../../../../../../support/vllm_wire_fixtures'

RSpec.describe Legion::Extensions::Llm::Vllm::Translator do
  subject(:translator) { described_class.new }

  it_behaves_like 'a canonical provider translator', described_class, wire_fixtures: VllmWireFixtures.cases

  describe '#capabilities' do
    it 'declares provider as vllm' do
      expect(translator.capabilities[:provider]).to eq('vllm')
    end

    it 'declares wire format as openai_compatible' do
      expect(translator.capabilities[:wire_format]).to eq('openai_compatible')
    end

    it 'declares tool_calls_as_text quirk' do
      expect(translator.capabilities[:tool_calls_as_text]).to be true
    end

    it 'declares forced_tool_choice quirk' do
      expect(translator.capabilities[:forced_tool_choice]).to be true
    end

    it 'declares thinking tags' do
      expect(translator.capabilities[:thinking_tags]).to include('think', 'thinking')
    end
  end

  describe '#render_request' do
    # Build a conformance fixture that always carries a selected model in metadata.
    # §9: the executor selects an exact model before render_request is called; specs
    # must mirror that invariant so the translator's ArgumentError guard is never
    # tripped by missing test data.
    def fixture_with_model(name, model: 'gemma-3-27b', **)
      base = Canonical::Conformance.fixture_symbolized(name)
      base.merge(metadata: { model: model })
    end

    it 'includes model from metadata' do
      req = Legion::Extensions::Llm::Canonical::Request.build(messages: [], metadata: { model: 'my-vllm-model' })
      expect(translator.render_request(req)[:model]).to eq('my-vllm-model')
    end

    it 'renders system prompt as first system message' do
      req = Legion::Extensions::Llm::Canonical::Request.from_hash(fixture_with_model('canonical_system_prompt_request'))
      wire = translator.render_request(req)
      expect(wire[:messages].first[:role]).to eq('system')
    end

    it 'renders tools in OpenAI function format' do
      req = Legion::Extensions::Llm::Canonical::Request.from_hash(fixture_with_model('canonical_tools_request'))
      wire = translator.render_request(req)
      expect(wire[:tools]).to be_an(Array)
      expect(wire[:tools].first[:function][:name]).to eq('get_weather')
    end

    it 'maps G18 params to wire format' do
      req = Legion::Extensions::Llm::Canonical::Request.from_hash(fixture_with_model('canonical_params_mapping_request'))
      wire = translator.render_request(req)

      expect(wire[:max_tokens]).to eq(2048)
      expect(wire[:temperature]).to eq(0.7)
      expect(wire[:stop]).to be_an(Array)
      expect(wire[:stop].first).to eq('[END]')
      expect(wire[:seed]).to eq(42)
    end

    # V2: the canonical request is the SOLE thinking authority — a plain
    # translator (no config dial) renders thinking for a request that asks
    # for it, carrying the resolved budget via the chat template.
    it 'renders thinking from the canonical request via chat_template_kwargs' do
      req = Legion::Extensions::Llm::Canonical::Request.from_hash(fixture_with_model('canonical_thinking_request'))
      expect(translator.render_request(req)[:chat_template_kwargs]).to eq(enable_thinking: true, thinking_budget: 4096)
    end

    # V2: a silent canonical request renders a silent wire — the per-instance
    # config dial no longer forks identical requests across instances.
    it 'renders no thinking kwargs when the canonical request is silent' do
      req = Legion::Extensions::Llm::Canonical::Request.build(messages: [], metadata: { model: 'm' })
      expect(translator.render_request(req)).not_to have_key(:chat_template_kwargs)
    end

    # New superset: enabled:false is an explicit OFF (forces a default-ON model off).
    it 'renders enable_thinking:false when thinking is explicitly disabled' do
      req = Legion::Extensions::Llm::Canonical::Request.build(messages: [], metadata: { model: 'm' },
                                                              thinking: Legion::Extensions::Llm::Canonical::Thinking::Config.build(enabled: false))
      expect(translator.render_request(req)[:chat_template_kwargs]).to eq(enable_thinking: false)
    end

    # Cross-axis: an effort-only client still yields a budget for the vLLM wire
    # via resolved_budget — never dropped, no params dual-home.
    it 'derives thinking_budget from an effort-only config via resolved_budget' do
      req = Legion::Extensions::Llm::Canonical::Request.build(messages: [], metadata: { model: 'm' },
                                                              thinking: Legion::Extensions::Llm::Canonical::Thinking::Config.build(effort: 'high'))
      expect(translator.render_request(req)[:chat_template_kwargs]).to eq(enable_thinking: true, thinking_budget: 16_384)
    end

    it 'renders positive budgets when loaded standalone, with or without caller configuration' do
      script = <<~RUBY
        require 'legion/extensions/llm/vllm/translator'

        request = Legion::Extensions::Llm::Canonical::Request.build(
          messages: [], metadata: { model: 'selected' },
          thinking: Legion::Extensions::Llm::Canonical::Thinking::Config.build(budget: 1024),
          params: Legion::Extensions::Llm::Canonical::Params.build(max_tokens: 16_384)
        )
        models = { selected: { provider_capabilities: { thinking_token_budget: true } } }
        configs = [nil, Object.new, {}, { models: models }, Struct.new(:models).new(models)]
        results = configs.map do |config|
          translator = Legion::Extensions::Llm::Vllm::Translator.new(config: config)
          translator.render_request(request).slice(:max_tokens, :chat_template_kwargs, :thinking_token_budget)
        end
        puts Legion::JSON.dump(results)
      RUBY
      stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-rbundler/setup', '-e', script)
      expect(status).to be_success, stderr
      legacy = { max_tokens: 16_384, chat_template_kwargs: { enable_thinking: true, thinking_budget: 1024 } }
      native = { max_tokens: 16_384, chat_template_kwargs: { enable_thinking: true }, thinking_token_budget: 1024 }
      expect(Legion::JSON.load(stdout)).to eq([legacy, legacy, legacy, native, native])
    end

    it 'uses the native sampler only for the selected model on the verified instance' do
      models = { 'verified' => { 'provider_capabilities' => { 'thinking_token_budget' => true } } }
      provider = Legion::Extensions::Llm::Vllm::Provider.new(vllm_api_base: 'http://fixture.invalid', models: models)
      request = Legion::Extensions::Llm::Canonical::Request.from_hash(fixture_with_model('canonical_thinking_request', model: 'verified'))
      wire = provider.translator.render_request(request)
      expect(wire[:chat_template_kwargs]).to eq(enable_thinking: true)
      expect(wire[:thinking_token_budget]).to eq(4096)
      expect(wire[:max_tokens]).to eq(request.params&.max_tokens)
      other = request.with(metadata: { model: 'other' })
      expect(provider.translator.render_request(other)[:chat_template_kwargs]).to eq(enable_thinking: true, thinking_budget: 4096)
      expect(provider.translator.render_request(other)).not_to have_key(:thinking_token_budget)
    end

    it 'keeps enabled, disabled and absent thinking distinct when the sampler is available' do
      renderer = described_class.new(config: { models: { verified: { provider_capabilities: { thinking_token_budget: true } } } })
      request = Legion::Extensions::Llm::Canonical::Request.build(messages: [], stream: true, metadata: { model: 'verified' })
      expect(renderer.render_request(request).keys & %i[thinking_token_budget chat_template_kwargs]).to be_empty
      disabled = request.with(thinking: Legion::Extensions::Llm::Canonical::Thinking::Config.build(enabled: false, budget: 1024))
      expect(renderer.render_request(disabled)[:chat_template_kwargs]).to eq(enable_thinking: false)
      expect(renderer.render_request(disabled)).not_to have_key(:thinking_token_budget)
      enabled = request.with(thinking: Legion::Extensions::Llm::Canonical::Thinking::Config.build(enabled: true))
      expect(renderer.render_request(enabled)).not_to have_key(:thinking_token_budget)
      effort = request.with(thinking: Legion::Extensions::Llm::Canonical::Thinking::Config.build(effort: 'low'))
      expect(renderer.render_request(effort)[:thinking_token_budget]).to eq(1024)
    end

    it 'renders tool_choice as named function for explicit choice' do
      fixture = fixture_with_model('canonical_tools_request').merge('tool_choice' => { name: 'get_weather' })
      req = Legion::Extensions::Llm::Canonical::Request.from_hash(fixture)
      wire = translator.render_request(req)
      expect(wire[:tool_choice]).to eq(type: 'function', function: { name: 'get_weather' })
    end

    it 'requests streaming token usage via stream_options.include_usage when streaming' do
      req = Legion::Extensions::Llm::Canonical::Request.build(messages: [], stream: true, metadata: { model: 'm' })
      expect(translator.render_request(req)[:stream_options]).to eq(include_usage: true)
    end

    it 'omits stream_options for non-streaming requests' do
      req = Legion::Extensions::Llm::Canonical::Request.build(messages: [], stream: false, metadata: { model: 'm' })
      expect(translator.render_request(req)).not_to have_key(:stream_options)
    end

    it 'lets a non-conforming backend opt out via config[:stream_token_usage] = false' do
      opted_out = described_class.new(config: { stream_token_usage: false })
      req = Legion::Extensions::Llm::Canonical::Request.build(messages: [], stream: true, metadata: { model: 'm' })
      expect(opted_out.render_request(req)).not_to have_key(:stream_options)
    end
  end

  describe '#parse_response' do
    context 'with an OpenAI-compatible simple text response' do
      it 'preserves text and stop_reason' do
        wire = {
          'choices' => [{ 'message' => { 'content' => 'I am fine today' }, 'finish_reason' => 'stop' }],
          'usage' => { 'prompt_tokens' => 12, 'completion_tokens' => 10 },
          'model' => 'vllm-test'
        }
        result = translator.parse_response(wire)
        expect(result).to be_a(Legion::Extensions::Llm::Canonical::Response)
        expect(result.text).to eq('I am fine today')
        expect(result.stop_reason).to eq(:end_turn)
      end
    end

    context 'with length finish_reason' do
      it 'maps to max_tokens' do
        wire = {
          'choices' => [{ 'message' => { 'content' => '' }, 'finish_reason' => 'length' }],
          'usage' => { 'prompt_tokens' => 12, 'completion_tokens' => 256 }
        }
        expect(translator.parse_response(wire).stop_reason).to eq(:max_tokens)
      end
    end

    context 'with tool call in content but tool_calls field empty' do
      it 'does not synthesize from plain text' do
        wire = {
          'choices' => [{ 'message' => { 'content' => 'Looking up weather for you!' } }],
          'usage' => { 'prompt_tokens' => 12, 'completion_tokens' => 10 }
        }
        result = translator.parse_response(wire)
        expect(result.tool_calls).to be_empty
      end
    end

    # V1: the parse side of thinking was untested — the strict factory
    # (Legion::Extensions::Llm::Canonical::Thinking.build) must construct valid data for the
    # Qwen-style reasoning wire, with or without a signature.
    context 'with reasoning_content metadata (Qwen-style thinking wire)' do
      it 'builds a Legion::Extensions::Llm::Canonical::Thinking with content and nil signature' do
        wire = {
          'choices' => [{
            'message' => { 'content' => 'The answer is 42.', 'reasoning_content' => 'Let me work it out.' },
            'finish_reason' => 'stop'
          }],
          'usage' => { 'prompt_tokens' => 5, 'completion_tokens' => 20 },
          'model' => 'qwen3.6-27b'
        }
        result = translator.parse_response(wire)

        expect(result.text).to eq('The answer is 42.')
        expect(result.thinking).to be_a(Legion::Extensions::Llm::Canonical::Thinking)
        expect(result.thinking.content).to eq('Let me work it out.')
        expect(result.thinking.signature).to be_nil
      end

      it 'builds a Legion::Extensions::Llm::Canonical::Thinking carrying the wire signature' do
        wire = {
          'choices' => [{
            'message' => {
              'content' => 'The answer is 42.',
              'reasoning_content' => 'Let me work it out.',
              'reasoning_signature' => 'sig-abc'
            },
            'finish_reason' => 'stop'
          }],
          'usage' => { 'prompt_tokens' => 5, 'completion_tokens' => 20 }
        }
        result = translator.parse_response(wire)

        expect(result.thinking.signature).to eq('sig-abc')
      end
    end

    # V4: the declared tool_calls_as_text quirk stays, but a synthesized
    # call with unparseable arguments fails the call (the strict
    # ToolArguments policy) instead of fabricating empty arguments, and no
    # source is stamped (attribution is the executor's fact, not the
    # provider's).
    context 'with a synthesized text tool call (V4)' do
      it 'synthesizes a call with parsed arguments and nil source' do
        wire = {
          'choices' => [{
            'message' => { 'content' => '{"name": "get_weather", "arguments": {"city": "SF"}}' },
            'finish_reason' => 'stop'
          }],
          'usage' => { 'prompt_tokens' => 3, 'completion_tokens' => 8 }
        }
        result = translator.parse_response(wire)

        expect(result.tool_calls.size).to eq(1)
        expect(result.tool_calls.first.name).to eq('get_weather')
        expect(result.tool_calls.first.arguments).to eq(city: 'SF')
        expect(result.tool_calls.first.source).to be_nil
      end

      it 'raises on unparseable synthesized arguments instead of fabricating {}' do
        wire = {
          'choices' => [{
            'message' => { 'content' => '{"name": "get_weather", "arguments": "{not-valid-json"}' },
            'finish_reason' => 'stop'
          }],
          'usage' => { 'prompt_tokens' => 3, 'completion_tokens' => 8 }
        }
        expect { translator.parse_response(wire) }.to raise_error(ArgumentError, /tool call arguments/)
      end
    end

    # V16: a non-completion body is a transport/contract fault — it fails
    # loud instead of completing the call with a successful :error response.
    context 'with a non-completion body (V16)' do
      it 'raises on a non-Hash body' do
        expect { translator.parse_response('not a completion') }
          .to raise_error(ArgumentError, /expected a Hash completion body/)
      end

      it 'raises on a Hash body that carries no choices' do
        expect { translator.parse_response({ 'error' => { 'message' => 'boom' } }) }
          .to raise_error(ArgumentError, /no choices/)
      end
    end
  end

  # The provider-translator edge (O03a) must normalize the OpenAI Chat wire
  # usage dialect (prompt_tokens/completion_tokens + nested *_details) into
  # canonical keys BEFORE from_hash — otherwise the wire spellings fold into
  # metadata and input_tokens/output_tokens resolve to nil (rendered 0).
  describe '#parse_response usage (OpenAI wire dialect normalization)' do
    it 'maps prompt_tokens/completion_tokens to canonical input/output tokens' do
      wire = {
        'model' => 'vllm-test',
        'choices' => [{ 'message' => { 'content' => 'hi' }, 'finish_reason' => 'stop' }],
        'usage' => { 'prompt_tokens' => 12, 'completion_tokens' => 34 }
      }
      usage = translator.parse_response(wire).usage
      expect(usage.input_tokens).to eq(12)
      expect(usage.output_tokens).to eq(34)
    end

    it 'extracts nested cached_tokens and reasoning_tokens (Chat API details)' do
      wire = {
        'model' => 'vllm-test',
        'choices' => [{ 'message' => { 'content' => 'hi' }, 'finish_reason' => 'stop' }],
        'usage' => {
          'prompt_tokens' => 1000,
          'completion_tokens' => 50,
          'prompt_tokens_details' => { 'cached_tokens' => 800 },
          'completion_tokens_details' => { 'reasoning_tokens' => 20 }
        }
      }
      usage = translator.parse_response(wire).usage
      expect(usage.input_tokens).to eq(1000)
      expect(usage.output_tokens).to eq(50)
      expect(usage.cache_read_tokens).to eq(800)
      expect(usage.thinking_tokens).to eq(20)
    end

    it 'normalizes symbol-keyed usage (from Legion::JSON.load)' do
      wire = {
        'model' => 'vllm-test',
        'choices' => [{ 'message' => { 'content' => 'hi' }, 'finish_reason' => 'stop' }],
        'usage' => { prompt_tokens: 5, completion_tokens: 7, prompt_tokens_details: { cached_tokens: 3 } }
      }
      usage = translator.parse_response(wire).usage
      expect(usage.input_tokens).to eq(5)
      expect(usage.output_tokens).to eq(7)
      expect(usage.cache_read_tokens).to eq(3)
    end
  end

  describe 'stop_reason mapping' do
    it 'maps stop to end_turn' do
      wire = { 'choices' => [{ 'message' => { 'content' => '' }, 'finish_reason' => 'stop' }] }
      expect(translator.parse_response(wire).stop_reason).to eq(:end_turn)
    end

    it 'maps length to max_tokens' do
      wire = { 'choices' => [{ 'message' => { 'content' => '' }, 'finish_reason' => 'length' }] }
      expect(translator.parse_response(wire).stop_reason).to eq(:max_tokens)
    end

    # V9: vLLM's documented in-band failure maps to :error (honest), and an
    # unknown future finish_reason is a contract error — not a silent
    # default to the most benign semantic.
    it 'maps abort to error' do
      wire = { 'choices' => [{ 'message' => { 'content' => '' }, 'finish_reason' => 'abort' }] }
      expect(translator.parse_response(wire).stop_reason).to eq(:error)
    end

    it 'preserves the shared unknown stop state without inventing a successful stop reason' do
      wire = { 'choices' => [{ 'message' => { 'content' => '' }, 'finish_reason' => 'new-provider-state' }] }
      expect(translator.parse_response(wire).stop_reason).to be_nil
    end
  end

  describe '#parse_chunk' do
    # V10: canonical-shaped chunks are the explicit conformance edge.
    # (Unknown chunk TYPES pass through by the core's consume-side G20d
    # contract; a malformed MEMBER SHAPE is wiring corruption — under the
    # old debug-log rescue it was silently dropped, now it raises.)
    it 'rejects canonical echo data instead of treating it as provider wire' do
      expect { translator.parse_chunk({ 'type' => 'text_delta', 'delta' => 'hi', 'request_id' => 'r1' }) }
        .to raise_error(ArgumentError, /provider-wire chunk/)
      expect { translator.parse_response({ 'text' => 'hi', 'stop_reason' => 'end_turn' }) }
        .to raise_error(ArgumentError, /no choices/)
    end

    it 'raises on a malformed canonical chunk instead of dropping it' do
      expect { translator.parse_chunk({ 'type' => 'text_delta', 'usage' => 'garbage' }) }
        .to raise_error(ArgumentError)
    end
  end
end
