# lex-llm-vllm

vLLM provider adapter for LegionIO. It translates Canonical requests into the
OpenAI-compatible vLLM dialect, returns Canonical responses and chunks, and
publishes model evidence through the shared inventory discovery pipeline.

Namespace: `Legion::Extensions::Llm::Vllm`. Provider family: `:vllm`.
Requires Ruby 3.4+ and released `lex-llm >= 0.8.6`.

## Installation

Add `gem 'lex-llm-vllm'` to the LegionIO application's Gemfile and run
`bundle install`. The host discovers the extension normally. For library loading:

```ruby
require 'legion/extensions/llm/vllm'
```

Applications use the existing Legion LLM inference entry points. Provider
selection belongs to the shared Router and Inventory; this adapter does not
choose another provider or launch a separate workflow.

## Configuration

Configure instances under `extensions.llm.vllm.instances` through Legion Settings:

```yaml
extensions:
  llm:
    vllm:
      instances:
        primary:
          endpoint: "http://localhost:8000"
          tier: local
          credentials:
            api_key: null
          usage:
            inference: true
            embedding: true
            image: true
          limits:
            concurrency: 1
```

`endpoint`, `base_url` and `api_base` normalize to `vllm_api_base`; a trailing
`/v1` is removed. Direct Provider configuration uses `vllm_api_base` and
`vllm_api_key`. Each executable instance needs its own explicit endpoint.
Discovery skips disabled instances and instances without an endpoint. It does
not probe for an unconfigured local server.

Credentials are optional for servers that permit unauthenticated access. When
configured, the API key is sent as a Bearer token alongside native identity
headers. Existing framework authentication and exposure controls still apply.

## Discovery and inventory

`Legion::Extensions::Llm::Vllm::Actor::Discovery` inherits the shared periodic
discovery actor. Its runner is
`Legion::Extensions::Llm::Vllm::Runners::Discovery`, which supplies vLLM catalog,
authentication, callable and offering hooks to
`Legion::Extensions::Llm::Discovery::Pipeline`.

The shared actor refreshes at startup and on its configured interval. It reads
`instances.default.discovery_interval`, then `discovery.interval_seconds`, with
a 300-second fallback. The pipeline owns catalog access, readiness, callable
replacement, publication and retirement. Catalog, binding and evidence hooks live
on the discovery helper owner.
The timer calls the native pipeline directly; these hooks are not registered jobs.

`/v1/models` supplies per-model evidence, including `max_model_len`. Chat and
embedding models advertise their separate operations. Revision evidence comes
only from a supplied `revision` or `model_revision`; a served alias or binding
fingerprint does not establish the weights revision.

`Provider#discover_offerings(live:, raise_on_unreachable:, **filters)` reads
inventory lanes from the in-memory Registry snapshot. Its compatibility keywords
do not trigger HTTP discovery. `list_models` and management calls do not replace
the discovery writer or publish a second availability stream.

## Completion and translation contract

`Helpers::Callable#chat(messages, model:, **rest)` and
`#stream_chat(messages, model:, **rest, &block)` preserve the shared callable API.
Messages and tool definitions must be Canonical types. Completion parameters are
carried by `Legion::Extensions::Llm::Canonical::Params`. Embeddings retain
`embed(text:, model:, **rest)`; token counting retains
`count_tokens(messages:, model:, **rest)`.

The adapter preserves ordered canonical URL/base64 image blocks and their
`detail`. It omits provider-specific cache-control fields from the vLLM wire.
Synchronous responses retain the actual rendered tool offer on the call stack:
text is recovered as a tool call only for an offered and permitted name.
No-tools requests, `tool_choice: none`, JSON Object and JSON Schema responses
retain literal text. Explicit typed tool calls remain visible to the executor.
Malformed candidate JSON is reported without including its contents in the
exception message. Streaming uses the shared chunk lifecycle.

Ordinary calls retain the shared connection's configured retries. The withdrawn
`submit_once` option is rejected explicitly before HTTP dispatch; this adapter
does not promise one physical submission. A requirement for that effect remains
unproved until the execution owners verify the actual supported path.

## Structured output

Discovery publishes implementation evidence for chat catalog cards identifying
`object: model` and `owned_by: vllm`. Generic cards remain unknown. Embedding-only
models and explicit catalog exclusions remain ineligible. An operator opt-in
alone does not establish provider capability.

Set `enable_structured_output: false` at provider, instance or model scope to opt
out. The shared settings cascade owns precedence. The translator preserves
supplied JSON Schema names and adds `response` only to an unnamed envelope.

## Thinking budgets

The Canonical request owns thinking intent. Omitted thinking leaves the wire
silent; disabled thinking emits `chat_template_kwargs.enable_thinking: false`.
An enabled positive budget ordinarily uses the template's `thinking_budget`
hint. A template can ignore this hint.

For an independently verified instance/model pair, select the native sampling
field with this model setting:

```yaml
models:
  example-model:
    provider_capabilities:
      thinking_token_budget: true
```

The adapter then emits `thinking_token_budget` alongside the enabled template
hint. This setting does not enable thinking, select a model or change
`max_tokens`. Verify support in the actual deployed model runner and parser.
Dialect settings are captured by the native callable claim. The discovery owner's
existing remove-and-reclaim lifecycle applies later changes; a catalog refresh
alone does not replace admitted execution configuration. Active leases retain
their captured settings until release. Thinking policy does not alter physical
endpoint identity.

## Fleet requests

Per-instance `fleet.enabled: true` and `fleet.respond_to_requests: true` opt into
the shared responder's eligibility checks. `Actor::FleetWorker` delegates to
`Runners::FleetWorker.handle_fleet_request`, then to the shared
`Legion::Extensions::Llm::Fleet::ProviderResponder`. Host subscription activation
and remote exposure are separate framework decisions; eligibility alone does
not establish delivery. The adapter does not own a second fleet routing policy.

## Logging

State-changing management calls and fleet request entry log at `info`. Provider
rendering, parsed reply metadata and Callable operations log at `debug`; failures
use the native exception logger at `warn` or `error`. Provider outcomes retain
their bounded class-name reasons. A model-loading response remains request-local,
and programming/contract errors stay visible to their caller.

## Management endpoints

| Provider method | HTTP operation |
| --- | --- |
| `health(live: false, **)` | `GET /health` |
| `version(**)` | `GET /version` |
| `reset_prefix_cache(reset_running_requests: nil, reset_external: nil, **)` | `POST /reset_prefix_cache` |
| `reset_mm_cache(**)` | `POST /reset_mm_cache` |
| `sleep(level: 1, **)` | `POST /sleep` |
| `wake_up(tags: nil, **)` | `POST /wake_up` |

Call management operations only under the deployment's normal operator controls.

## Source map

| Path under `lib/legion/extensions/` | Responsibility |
| --- | --- |
| `llm/vllm.rb` | Defaults, configuration normalization and instance discovery |
| `llm/vllm/helpers/callable.rb` | Shared callable boundary |
| `llm/vllm/provider.rb` | Provider rendering, request-bound sync parsing and management |
| `llm/vllm/translator.rb` | Canonical request/response and chunk translation |
| `llm/vllm/runners/discovery.rb` | Local native discovery pipeline receiver |
| `llm/vllm/helpers/discovery.rb` | Provider catalog evidence and binding hooks |
| `llm/vllm/helpers/fleet_worker.rb` | Fleet envelope metadata observation |
| `llm/vllm/actors/discovery.rb` | Shared discovery actor subclass |
| `llm/vllm/{actors,runners}/fleet_worker.rb` | Native fleet responder integration |

## Development

Local gates and CI resolve declared released dependencies from RubyGems; neither
CI nor security installs an unpublished source companion.

```sh
bundle install
mkdir -p tmp
bundle exec rspec --format json --out tmp/rspec_results.json --format progress --out tmp/rspec_progress.txt
bundle exec rubocop -A
```

## License

MIT
