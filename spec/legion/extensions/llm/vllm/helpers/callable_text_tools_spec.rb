# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/llm/vllm/helpers/callable'

RSpec.describe Legion::Extensions::Llm::Vllm::Helpers::Callable do
  subject(:callable) { described_class.new(instance_cfg: { vllm_api_base: 'http://localhost:8000' }, logger: Legion::Logging.log) }

  let(:messages) { [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'Show a JSON example.')] }
  let(:tools) do
    { lookup: Legion::Extensions::Llm::Canonical::ToolDefinition.build(name: 'lookup', description: 'Find a plant.', parameters: { type: 'object', properties: {} }) }
  end
  let(:text) { '{"name":"lookup","arguments":{"plant":"rosemary"}}' }
  let(:message) { { 'role' => 'assistant', 'content' => text } }
  let(:wire) { [] }
  let(:request) { Struct.new(:headers).new({ 'X-Existing' => 'provider' }) }

  before do
    allow_any_instance_of(Legion::Extensions::Llm::Connection).to receive(:post) do |_connection, _url, payload, &configure|
      wire << payload
      configure.call(request)
      Struct.new(:body).new({
                              'model' => payload[:model], 'choices' => [{ 'message' => message, 'finish_reason' => 'stop' }],
                              'usage' => { 'prompt_tokens' => 12, 'completion_tokens' => 6 }
                            })
    end
  end

  it 'keeps programming and contract errors visible instead of normalizing them as provider failures' do
    [ArgumentError, NameError, TypeError, NotImplementedError].each do |type|
      error = type.new('programming defect')
      expect { callable.normalize_dispatch_error(error: error, trace: 'extra') }.to(raise_error { |raised| expect(raised).to equal(error) })
    end
  end

  it 'classifies the actual model-loading signal at the production Callable boundary' do
    error = Faraday::ServerError.new('not ready', { status: 503, body: 'model is still loading' })
    outcome = callable.normalize_dispatch_error(error: error)
    expect(outcome.kind).to eq(:model_not_ready)
    expect(outcome.kind).not_to eq(:instance_unavailable)
  end

  it 'rejects the withdrawn submission option before either completion path reaches HTTP' do
    [true, false].each do |value|
      expect { callable.chat(messages, model: 'sample', submit_once: value) }
        .to raise_error(ArgumentError, /unsupported execution option: submit_once/)
      expect { callable.stream_chat(messages, model: 'sample', submit_once: value) { |_chunk| nil } }
        .to raise_error(ArgumentError, /unsupported execution option: submit_once/)
    end
    expect(wire).to be_empty

    expect(callable.chat(messages, model: 'sample').text).to eq(text)
    expect(wire.last).not_to have_key(:submit_once)
  end

  it 'reports malformed JSON candidates without logging their content' do
    message['content'] = '{"name":"lookup","arguments":"private-example"'
    translator = callable.send(:provider).translator
    allow(translator).to receive(:handle_exception)

    reply = callable.chat(messages, model: 'sample', tools: tools)
    expect(translator).to have_received(:handle_exception) do |error, **context|
      expect(error).to be_a(Legion::JSON::ParseError)
      expect(error.message).not_to include('private-example')
      expect(context).to include(level: :warn, operation: 'vllm.translator.text_tool_parse')
    end
    expect(reply.text).to eq(message['content'])
    expect(reply.tool_calls).to be_empty
  end

  it 'preserves literal data without tools, including a name in prose or malformed example arguments' do
    [text, '{"name":"rosemary"}', 'Example: {"name":"rosemary"}.', '{"name":"lookup","arguments":"invalid"}'].each_with_index do |content, index|
      message['content'] = content
      message['tool_calls'] = [] if index.positive?
      reply = callable.chat(messages, model: 'sample', headers: { 'X-Trace' => 'caller', 'X-Existing' => 'caller' })
      expect(reply.text).to eq(content)
      expect(reply.tool_calls).to be_empty
      expect(reply.stop_reason).to eq(:end_turn)
      expect(reply.usage).to have_attributes(input_tokens: 12, output_tokens: 6)
      expect(wire.last).not_to have_key(:tools)
      expect(request.headers).to eq('X-Trace' => 'caller', 'X-Existing' => 'provider')
    end
  end

  it 'uses each rendered request to decide whether text can describe a tool call' do
    %i[auto none lookup required].each do |choice|
      reply = callable.chat(messages, model: 'sample', tools: tools, tool_prefs: { choice: choice })
      expect(wire.last.fetch(:tools).first.dig(:function, :name)).to eq('lookup')
      if choice == :none
        expect(wire.last[:tool_choice]).to eq('none')
        expect(reply.text).to eq(text)
        expect(reply.tool_calls).to be_empty
      else
        expect(reply.tool_calls).to contain_exactly(have_attributes(name: 'lookup', arguments: { plant: 'rosemary' }, source: nil))
      end
    end
  end

  it 'keeps typed calls visible to the executor even without an offered tool' do
    function = { 'name' => 'lookup', 'arguments' => '{"plant":"sage"}' }
    message['tool_calls'] = [{ 'id' => 'typed', 'type' => 'function', 'function' => function }]
    reply = callable.chat(messages, model: 'sample')
    expect(reply.tool_calls).to contain_exactly(have_attributes(id: 'typed', name: 'lookup', arguments: { 'plant' => 'sage' }, source: nil))
    function['arguments'] = 'invalid'
    expect { callable.chat(messages, model: 'sample') }.to raise_error(ArgumentError, /tool call arguments/)
  end

  it 'ignores unoffered names before decoding arguments and never promotes a nested name' do
    ['{"name":"rosemary"}', 'Example: {"name":"rosemary"}.', '{"name":"other","arguments":"invalid"}',
     '{"name":"other","arguments":{"name":"lookup"}}'].each do |content|
      message['content'] = content
      reply = callable.chat(messages, model: 'sample', tools: tools)
      expect(reply.text).to eq(content)
      expect(reply.tool_calls).to be_empty
    end
  end

  it 'keeps an exact match on the requested function and rejects a different offered function' do
    other = tools.fetch(:lookup).with(name: 'other')
    reply = callable.chat(messages, model: 'sample', tools: tools.merge(other: other), tool_prefs: { choice: :other })
    expect(wire.last[:tool_choice]).to eq(type: 'function', function: { name: 'other' })
    expect(reply.tool_calls).to be_empty
    expect(reply.text).to eq(text)
  end

  it 'retains literal structured output even if a field names an offered tool' do
    document = { type: 'object', properties: { name: { type: 'string' } }, required: ['name'] }
    message['content'] = '{"name":"lookup"}'
    formats = [{ type: 'json_schema', json_schema: { schema: document } }, { type: 'json_object' }, 'json_object']
    formats.each do |format|
      reply = callable.chat(messages, model: 'sample', tools: tools, response_format: format)
      expect(reply.text).to eq(message.fetch('content'))
      expect(reply.tool_calls).to be_empty
    end
    expect(wire.first[:response_format]).to eq(type: 'json_schema', json_schema: { name: 'response', schema: document })
    expect(wire.last[:response_format]).to eq('json_object')
  end

  it 'preserves a typed call alongside structured output and allows a later plain text plan' do
    function = { 'name' => 'lookup', 'arguments' => '{"plant":"sage"}' }
    message['tool_calls'] = [{ 'id' => 'typed', 'type' => 'function', 'function' => function }]
    reply = callable.chat(messages, model: 'sample', tools: tools, response_format: { type: 'json_object' })
    expect(reply.tool_calls).to contain_exactly(have_attributes(id: 'typed', name: 'lookup', arguments: { 'plant' => 'sage' }))
    message.delete('tool_calls')
    plain = callable.chat(messages, model: 'sample', tools: tools, response_format: { type: 'text' })
    expect(plain.tool_calls).to contain_exactly(have_attributes(name: 'lookup', arguments: { plant: 'rosemary' }))
  end
end
