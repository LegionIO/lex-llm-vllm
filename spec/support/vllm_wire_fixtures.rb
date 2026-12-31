# frozen_string_literal: true

# Literal provider-wire inputs and independent Canonical expectations. No
# translator implementation, canonical echo input or inferred provider facts.
module VllmWireFixtures
  def self.cases
    {
      'canonical_simple_text_response' => {
        wire: {
          'model' => 'wire-model', 'choices' => [{ 'message' => { 'content' => 'Hello world' }, 'finish_reason' => 'stop' }],
          'usage' => { 'prompt_tokens' => 12, 'completion_tokens' => 3, 'prompt_tokens_details' => { 'cached_tokens' => 4 },
                       'completion_tokens_details' => { 'reasoning_tokens' => 1 } }
        },
        expected: {
          text: 'Hello world', model: 'wire-model', stop_reason: 'end_turn', tool_calls: [],
          usage: { input_tokens: 12, output_tokens: 3, cache_read_tokens: 4, thinking_tokens: 1 },
          metadata: { completion_tokens_details: { 'reasoning_tokens' => 1 } }
        }
      },
      'canonical_tool_use_response' => {
        wire: {
          'model' => 'wire-model', 'choices' => [{ 'message' => { 'content' => '', 'tool_calls' => [
            { 'id' => 'call-one', 'type' => 'function', 'function' => { 'name' => 'get_weather', 'arguments' => '{"city":"Oslo"}' } }
          ] }, 'finish_reason' => 'tool_calls' }], 'usage' => { 'prompt_tokens' => 7, 'completion_tokens' => 2 }
        },
        expected: {
          text: '', model: 'wire-model', stop_reason: 'tool_use', usage: { input_tokens: 7, output_tokens: 2 },
          tool_calls: [{ id: 'call-one', name: 'get_weather', arguments: { 'city' => 'Oslo' }, source: nil }]
        }
      },
      'canonical_thinking_response' => {
        wire: {
          'model' => 'wire-model', 'choices' => [{ 'message' => {
            'content' => '42', 'reasoning_content' => 'Let me think.', 'reasoning_signature' => 'wire-signature'
          }, 'finish_reason' => 'stop' }], 'usage' => { 'prompt_tokens' => 9, 'completion_tokens' => 4 }
        },
        expected: {
          text: '42', model: 'wire-model', stop_reason: 'end_turn', tool_calls: [],
          thinking: { content: 'Let me think.', signature: 'wire-signature' },
          usage: { input_tokens: 9, output_tokens: 4 }, metadata: { reasoning_content: 'Let me think.' }
        }
      },
      'canonical_error_response' => {
        wire: { 'model' => 'wire-model', 'choices' => [{ 'message' => { 'content' => 'Aborted' }, 'finish_reason' => 'abort' }] },
        expected: { text: 'Aborted', model: 'wire-model', stop_reason: 'error', tool_calls: [], usage: nil }
      },
      'canonical_empty_response' => {
        wire: { 'model' => 'wire-model', 'choices' => [{ 'message' => { 'content' => '' }, 'finish_reason' => 'stop' }] },
        expected: { text: '', model: 'wire-model', stop_reason: 'end_turn', tool_calls: [], usage: nil }
      },
      'canonical_streaming_text_chunks' => {
        wire: [
          { 'id' => 'text-stream', 'choices' => [{ 'delta' => { 'content' => 'Hello' }, 'finish_reason' => nil }] },
          { 'id' => 'text-stream', 'choices' => [{ 'delta' => { 'content' => ' world' }, 'finish_reason' => nil }] },
          { 'id' => 'text-stream', 'choices' => [{ 'delta' => {}, 'finish_reason' => 'stop' }],
            'usage' => { 'prompt_tokens' => 10, 'completion_tokens' => 2 } }
        ],
        expected: { chunks: [
          { type: 'text_delta', delta: 'Hello', request_id: 'text-stream', index: 0 },
          { type: 'text_delta', delta: ' world', request_id: 'text-stream', index: 0 },
          { type: 'usage', usage: { input_tokens: 10, output_tokens: 2 }, request_id: 'text-stream', index: nil },
          { type: 'done', stop_reason: 'end_turn', request_id: 'text-stream', index: nil }
        ] }
      },
      'canonical_streaming_thinking_chunks' => {
        wire: [
          { 'id' => 'thinking-stream', 'choices' => [{ 'delta' => { 'reasoning_content' => 'Let me think.' }, 'finish_reason' => nil }] },
          { 'id' => 'thinking-stream', 'choices' => [{ 'delta' => { 'content' => '42' }, 'finish_reason' => nil }] },
          { 'id' => 'thinking-stream', 'choices' => [{ 'delta' => {}, 'finish_reason' => 'stop' }],
            'usage' => { 'prompt_tokens' => 8, 'completion_tokens' => 4, 'completion_tokens_details' => { 'reasoning_tokens' => 2 } } }
        ],
        expected: { chunks: [
          { type: 'thinking_delta', delta: 'Let me think.', request_id: 'thinking-stream', index: 0 },
          { type: 'text_delta', delta: '42', request_id: 'thinking-stream', index: 0 },
          { type: 'usage', usage: { input_tokens: 8, output_tokens: 4, thinking_tokens: 2 }, request_id: 'thinking-stream', index: nil },
          { type: 'done', stop_reason: 'end_turn', request_id: 'thinking-stream', index: nil }
        ] }
      },
      'canonical_streaming_tool_call_chunks' => {
        wire: [
          { 'id' => 'tool-stream', 'choices' => [{ 'delta' => { 'tool_calls' => [
            { 'index' => 0, 'id' => 'call-one', 'function' => { 'name' => 'get_weather', 'arguments' => '{"city":' } }
          ] }, 'finish_reason' => nil }] },
          { 'id' => 'tool-stream', 'choices' => [{ 'delta' => { 'tool_calls' => [
            { 'index' => 0, 'function' => { 'arguments' => '"Oslo"}' } }
          ] }, 'finish_reason' => nil }] },
          { 'id' => 'tool-stream', 'choices' => [{ 'delta' => {}, 'finish_reason' => 'tool_calls' }] }
        ],
        expected: { chunks: [
          { type: 'tool_call_delta', tool_call: { id: 'call-one', name: 'get_weather', arguments: '{"city":', index: 0 }, request_id: 'tool-stream', index: 0 },
          { type: 'tool_call_delta', tool_call: { id: nil, name: nil, arguments: '"Oslo"}', index: 0 }, request_id: 'tool-stream', index: 0 },
          { type: 'done', stop_reason: 'tool_use', request_id: 'tool-stream', index: nil }
        ] }
      },
      'canonical_streaming_error_chunks' => {
        wire: [{ 'id' => 'error-stream', 'error' => { 'message' => 'Engine aborted', 'type' => 'engine_error' } }],
        expected: { chunks: [
          { type: 'error', error: { 'message' => 'Engine aborted', 'type' => 'engine_error' }, request_id: 'error-stream' }
        ] }
      }
    }
  end
end
