# frozen_string_literal: true

require 'spec_helper'

# The Actors::Every stub ships in spec_helper (before the gem load) so the
# shared discovery actor and the vLLM Actor::Discovery are already defined.
require 'legion/extensions/llm/vllm/runners/discovery'
require 'legion/extensions/llm/vllm/actors/discovery'

# vLLM discovery: ONLY the provider-owned delta is proven here. The shared
# Discovery::Pipeline behavior (claim/activation mechanics, D4 recovery,
# cadence, replace semantics, write-time lane weights, shutdown) is a shared
# contract — proven at the shared owner (lex-llm). This spec keeps:
#   * build_offering_draft — the vLLM evidence delta (capability/operation
#     evidence, context evidence);
#   * catalog_base_url / auth_token — exercised through derive_physical_id;
#   * the config-name identity rule (two names, one endpoint);
#   * D16/V3 loud discovery failures against the vLLM catalog boundary;
#   * actor periodicity (D9).
RSpec.describe Legion::Extensions::Llm::Vllm::Runners::Discovery do
  subject(:runner) { described_class }

  let(:registry) { Legion::Extensions::Llm::Inventory::Registry }

  let(:raw_instances) do
    {
      apollo: { vllm_api_base: 'http://apollo:8000', tier: :local },
      helios: { vllm_api_base: 'http://helios:8001', tier: :local, vllm_api_key: 'sk-helios' }
    }
  end

  let(:models) do
    [
      { id: 'meta-llama/Llama-3.1-8B-Instruct', max_model_len: 131_072 },
      { id: 'BAAI/bge-large-en-v1.5', type: 'embedding', max_model_len: 512 }
    ]
  end

  let(:ready_result) do
    Legion::Extensions::Llm::Inventory::ReadinessResult.new(
      ready: true, reason: 'vLLM /health returned 200', metadata: { status: 200 }
    )
  end

  def key(instance_id)
    Legion::Extensions::Llm::Inventory::Identity::InstanceKey.new(provider_family: :vllm, instance_id: instance_id)
  end

  def apollo_physical_id
    runner.derive_physical_id(instance_cfg: { vllm_api_base: 'http://apollo:8000' })
  end

  def helios_physical_id
    runner.derive_physical_id(instance_cfg: { vllm_api_base: 'http://helios:8001', vllm_api_key: 'sk-helios' })
  end

  def settings_tree
    Legion::Settings[:extensions][:llm][:vllm]
  end

  # Legion::Settings has no module-level []=, but [:extensions] returns a live
  # mutable Hash — set the vllm subtree in place.
  def configure_vllm_settings(instances)
    Legion::Settings[:extensions][:llm] = {
      vllm: { instances: instances, discovery: { interval_seconds: 300 } }
    }
  end

  before do
    registry.reset!
    runner.reset_state!

    configure_vllm_settings(raw_instances)
    allow(Legion::Extensions::Llm::Vllm).to receive(:settings).and_return(settings_tree)
    allow(runner).to receive(:fetch_raw_models).and_return(models)
    allow(runner).to receive(:check_health) { ready_result }
  end

  # ── build_offering_draft: the vLLM evidence delta ──────────────────────────

  describe '.build_offering_draft' do
    let(:instance_key) do
      Legion::Extensions::Llm::Inventory::Identity::InstanceKey.new(
        provider_family: :vllm, instance_id: 'apollo', physical_id: '10.0.0.1:8000'
      )
    end

    let(:model_data) { { id: 'gemma-4-31b-it', max_model_len: 1_010_000 } }

    def build(instance_cfg)
      runner.build_offering_draft(
        instance_cfg: instance_cfg, instance_key: instance_key,
        model_id: 'gemma-4-31b-it', model_data: model_data
      )
    end

    def build_for(instance_cfg, model_data)
      runner.build_offering_draft(
        instance_cfg: instance_cfg, instance_key: instance_key,
        model_id: model_data[:id], model_data: model_data
      )
    end

    def cap(draft, capability)
      draft.capability_evidence[capability]
    end

    describe 'tools capability evidence' do
      it 'is :supported from provider-implementation evidence when no config gate is set' do
        evidence = cap(build({ tier: :direct }), :tools)
        expect(evidence.status).to eq(:supported)
        expect(evidence.source).to eq(:provider_implementation)
      end

      it 'is :supported when the instance explicitly enables tools' do
        evidence = cap(build({ tier: :direct, enable_tools: true }), :tools)
        expect(evidence.status).to eq(:supported)
        expect(evidence.source).to eq(:provider_implementation)
      end

      it 'keeps implementation support separate from operator tool controls' do
        cfg = { tier: :direct, enable_tools: false, models: { 'gemma-4-31b-it': { enable_tools: false } } }
        evidence = cap(build(cfg), :tools)
        expect(evidence).to be_supported
        expect(evidence.source).to eq(:provider_implementation)
      end
    end

    describe 'structured output evidence' do
      let(:native) { model_data.merge(object: 'model', owned_by: 'vllm') }

      it 'retains the original capability builder keywords for direct callers' do
        evidence = runner.send(:build_capability_evidence, instance_cfg: {}, model_id: native[:id], embed_supported: false)

        expect(evidence.fetch(:completion)).to be_supported
        expect(evidence).not_to have_key(:structured_output)
      end

      it 'accepts a strict three-keyword override and leaves its frozen evidence intact' do
        override = runner.dup
        allow(override).to receive(:settings).and_return(settings_tree)
        supplied = {}.freeze
        override.define_singleton_method(:build_capability_evidence) do |instance_cfg:, model_id:, embed_supported:, **extra|
          unless instance_cfg.empty? && model_id == 'gemma-4-31b-it' && !embed_supported && extra.empty?
            raise 'unexpected arguments'
          end

          supplied
        end

        args = { instance_cfg: {}, instance_key: instance_key, model_id: native[:id], model_data: native }
        expect(override.build_offering_draft(**args).capability_evidence.fetch(:structured_output)).to be_supported
        expect(supplied).to be_empty

        denied = Legion::Extensions::Llm::Inventory::CapabilityEvidence.new(
          capability: :structured_output, status: :unsupported, source: :provider_catalog
        )
        supplied = { structured_output: denied }.freeze
        expect(override.build_offering_draft(**args).capability_evidence.fetch(:structured_output)).to equal(denied)
      end

      it 'leaves unverified models unknown even with an operator opt-in' do
        [model_data, native.except(:object), native.merge(owned_by: 'other'), native.merge(type: 'pooling')].each do |card|
          expect(build_for({ enable_structured_output: true }, card).capability_evidence).not_to have_key(:structured_output)
        end
      end

      it 'excludes embedding models and explicit catalog negatives even with an operator opt-in' do
        cards = [
          native.merge(type: 'embedding'), native.merge(capabilities: ['embedding']),
          native.merge(structured_output: false), native.merge(capabilities: { structured_output: false })
        ]
        cards.each do |card|
          expect(cap(build_for({ enable_structured_output: true }, card), :structured_output)).to be_unsupported
        end
      end

      it 'preserves proven support independently of the native operator eligibility cascade' do
        settings_tree[:enable_structured_output] = false
        cfg = { enable_structured_output: false, usage: { inference: false },
                models: { native[:id].to_sym => { enable_structured_output: false } } }
        evidence = cap(build_for(cfg, native), :structured_output)
        expect(evidence).to be_supported
        expect(evidence.source).to eq(:provider_implementation)
        expect(Legion::Extensions::Llm::SettingsCascade.resolve_value(
                 provider_conf: settings_tree, instance_cfg: cfg, model: native[:id], key: :enable_structured_output
               )).to be(false)
      end
    end

    it 'retains String-keyed controls through the actual public native settings resolver' do
      settings_tree[:instances] = {
        primary: { 'models' => { 'gemma-4-31b-it' => { 'enable_tools' => false } }, 'enable_structured_output' => false }
      }
      %i[enable_tools enable_structured_output].each do |name|
        expect(Legion::Extensions::Llm::SettingsCascade.resolve(
                 provider_family: :vllm, instance: :primary, model: 'gemma-4-31b-it', key: name
               )).to be(false)
      end
      evidence = cap(build({ 'models' => { 'gemma-4-31b-it' => { 'enable_tools' => false } } }), :tools)
      expect(evidence).to be_supported
      expect(evidence.source).to eq(:provider_implementation)
    end

    it 'publishes the known negative completion, streaming and tool facts for embedding-only models' do
      draft = build_for({}, { id: 'embedding-only', type: 'embedding' })
      %i[completion streaming tools].each do |name|
        expect(cap(draft, name)).to be_unsupported
        expect(cap(draft, name).source).to eq(:provider_implementation)
      end
    end

    describe 'thinking capability evidence' do
      it 'stays :unknown with default_false source (thinking is a per-model chat-template fact)' do
        evidence = cap(build({ tier: :direct }), :thinking)
        expect(evidence.status).to eq(:unknown)
        expect(evidence.source).to eq(:default_false)
      end

      # V2: the enable_thinking config dial is deleted — it no longer
      # influences execution, so a config gate can no longer source the
      # evidence. The source is :default_false in every configuration.
      it 'stays :unknown with default_false source even when config sets enable_thinking' do
        evidence = cap(build({ tier: :direct, enable_thinking: true }), :thinking)
        expect(evidence.status).to eq(:unknown)
        expect(evidence.source).to eq(:default_false)
      end

      it 'stays :unknown with default_false source for a model-level gate' do
        cfg = { tier: :direct, models: { 'gemma-4-31b-it': { enable_thinking: true } } }
        evidence = cap(build(cfg), :thinking)
        expect(evidence.status).to eq(:unknown)
        expect(evidence.source).to eq(:default_false)
      end
    end

    describe 'regression guards' do
      it 'keeps completion and streaming as provider-implementation supported' do
        draft = build({ tier: :direct })
        expect(cap(draft, :completion)).to be_supported
        expect(cap(draft, :completion).source).to eq(:provider_implementation)
        expect(cap(draft, :streaming)).to be_supported
        expect(cap(draft, :streaming).source).to eq(:provider_implementation)
      end

      it 'advertises embedding only for embedding models, sourced from the catalog' do
        embed = build({ tier: :direct })
        expect(embed.capability_evidence[:embedding]).to be_nil

        embed_draft = build_for({ tier: :direct }, { id: 'bge-large', type: 'embedding', max_model_len: 512 })
        expect(cap(embed_draft, :embedding)).to be_supported
        expect(cap(embed_draft, :embedding).source).to eq(:provider_implementation)
      end

      it 'keeps vision :unknown without an explicit gate' do
        evidence = cap(build({ tier: :direct }), :vision)
        expect(evidence.status).to eq(:unknown)
        expect(evidence.source).to eq(:default_false)
      end

      # The model→context mapping moved from the deleted parse_list_models
      # response hook to the draft's context evidence (provider catalog).
      it 'maps max_model_len to the context evidence value' do
        draft = build_for({ tier: :direct }, { id: 'meta-llama/Llama-3.1-8B-Instruct', max_model_len: 131_072 })

        expect(draft.context_evidence.status).to eq(:known)
        expect(draft.context_evidence.value).to eq(131_072)
      end
    end

    describe 'operation evidence by model type' do
      let(:chat_model) { { id: 'gemma-4-31b-it', max_model_len: 1_010_000 } }
      let(:embed_model) { { id: 'bge-large', type: 'embedding', max_model_len: 512 } }

      it 'publishes chat: :supported and embed: :unsupported for a chat model' do
        draft = build_for({ tier: :direct }, chat_model)
        expect(draft.operation_evidence[:chat].status).to eq(:supported)
        expect(draft.operation_evidence[:stream_chat].status).to eq(:supported)
        expect(draft.operation_evidence[:embed].status).to eq(:unsupported)
        expect(draft.operation_evidence[:count_tokens].status).to eq(:unknown)
      end

      it 'publishes chat: :unsupported and embed: :supported for an embedding model' do
        draft = build_for({ tier: :direct }, embed_model)
        expect(draft.operation_evidence[:chat].status).to eq(:unsupported)
        expect(draft.operation_evidence[:stream_chat].status).to eq(:unsupported)
        expect(draft.operation_evidence[:embed].status).to eq(:supported)
      end

      it 'publishes the remaining embedding-model operations as authoritative :unsupported' do
        draft = build_for({ tier: :direct }, embed_model)
        %i[chat stream_chat image transcribe translate speak moderate count_tokens].each do |op|
          expect(draft.operation_evidence[op].status).to eq(:unsupported)
          expect(draft.operation_evidence[op].source).to eq(:provider_implementation)
        end
      end
    end
  end

  describe 'structured output publication' do
    let(:raw_instances) { { primary: { vllm_api_base: 'http://example.test', tier: :local } } }

    it 'keeps proven catalog support stable while native inference controls remain distinct on refresh' do
      card = { id: 'sample', object: 'model', owned_by: 'vllm', max_model_len: 8192 }
      allow(runner).to receive(:fetch_raw_models).and_return([card])
      evidence = lambda do |usage|
        raw_instances[:primary][:usage] = usage
        runner.refresh
        registry.snapshot.lanes_for(instance_key: key(:primary)).fetch(0).capability_evidence[:structured_output]
      end

      expect(evidence.call({})).to be_supported
      [{ 'inference' => false }, { inference: false }, false, [], { inference: {} }].each do |usage|
        expect(evidence.call(usage)).to be_supported
        expect(evidence.call({ 'inference' => true })).to be_supported
      end
    end

    it 'publishes native card evidence through /v1/models and replaces it when the catalog changes' do
      card = { id: 'sample', object: 'model', owned_by: 'vllm', max_model_len: 8192, permission: [{ allow_sampling: true }] }
      response = Struct.new(:status, :body).new(200, Legion::JSON.dump({ object: 'list', data: [card] }))
      connection = instance_double(Faraday::Connection)
      allow(connection).to receive(:get).with('/v1/models').and_return(response)
      allow(runner).to receive(:build_connection).and_return(connection)
      allow(runner).to receive(:fetch_raw_models).and_call_original

      runner.refresh
      previous = registry.snapshot.lanes_for(instance_key: key(:primary)).fetch(0)
      expect(previous.operation).to eq(:chat)
      expect(previous.capability_evidence.fetch(:structured_output)).to be_supported
      expect(previous.capability_evidence.fetch(:structured_output).source).to eq(:provider_implementation)

      response.body = Legion::JSON.dump({ object: 'list', data: [card.merge(structured_output: false)] })
      runner.refresh
      current = registry.snapshot.lanes_for(instance_key: key(:primary)).fetch(0)
      expect(current.lane_id).to eq(previous.lane_id)
      expect(current.capability_evidence.fetch(:structured_output)).to be_unsupported
      expect(current.capability_evidence.fetch(:structured_output).source).to eq(:provider_catalog)
      expect(previous.capability_evidence.fetch(:structured_output)).to be_supported
    end
  end

  it 'keeps physical binding public to the pipeline and outside registered runner operations' do
    expect(runner).to respond_to(:derive_physical_id)
    expect(runner.public_instance_methods(false)).to be_empty
    expect(runner).to respond_to(:catalog_base_url, :auth_token, :build_callable, :build_offering_draft, :refresh)
    expect(runner.methods(false)).not_to include(:derive_physical_id)
  end

  describe 'native publication preserves chat facts and separates missing and denied evidence' do
    let(:models) do
      [
        { id: 'chat-card', type: 'chat', object: 'model', owned_by: 'vllm', max_model_len: 8192 },
        { id: 'generic-card', type: 'chat', object: 'model', owned_by: 'generic', max_model_len: 8192 },
        { id: 'denied-card', type: 'chat', object: 'model', owned_by: 'vllm', structured_output: false, max_model_len: 8192 },
        { id: 'embedding-card', type: 'embedding', object: 'model', owned_by: 'vllm', max_model_len: 512 }
      ]
    end

    it 'publishes validated available native lanes without weakening non-embedding catalog eligibility' do
      runner.refresh
      snapshot = registry.snapshot
      expect(snapshot.instance(instance_key: key(:apollo)).availability.state).to eq(:available)
      lanes = snapshot.lanes_for(instance_key: key(:apollo))
      chat = lanes.find { |lane| lane.model == 'chat-card' && lane.operation == :chat }
      expect(chat).not_to be_nil
      draft = runner.build_offering_draft(instance_cfg: raw_instances[:apollo], instance_key: key(:apollo),
                                          model_id: 'chat-card', model_data: models.first)
      expect(draft.operation_evidence.fetch(:stream_chat)).to be_supported
      %i[completion streaming tools structured_output].each do |capability|
        expect(chat.capability_evidence.fetch(capability)).to be_supported
      end
      generic = lanes.find { |lane| lane.model == 'generic-card' && lane.operation == :chat }
      denied = lanes.find { |lane| lane.model == 'denied-card' && lane.operation == :chat }
      expect(generic.capability_evidence).not_to have_key(:structured_output)
      expect(denied.capability_evidence.fetch(:structured_output)).to be_unsupported
      embedding = lanes.find { |lane| lane.model == 'embedding-card' && lane.operation == :embed }
      expect(embedding).not_to be_nil
      %i[completion streaming tools structured_output].each do |capability|
        expect(embedding.capability_evidence.fetch(capability)).to be_unsupported
      end
      expect(lanes.any? { |lane| lane.model == 'embedding-card' && lane.operation == :chat }).to be(false)
    end
  end

  describe 'native thinking budget binding' do
    let(:claims) { [] }
    let(:budget_wires) { [] }

    before do
      allow(runner.publisher).to receive(:claim_instance).and_wrap_original do |original, **options|
        original.call(**options).tap { |token| claims << token }
      end
      allow_any_instance_of(Legion::Extensions::Llm::Connection).to receive(:post) do |_connection, _path, payload, &configure|
        budget_wires << payload
        configure&.call(Struct.new(:headers).new({}))
        Struct.new(:body).new({
                                'model' => payload[:model],
                                'choices' => [{ 'message' => { 'content' => 'configured' }, 'finish_reason' => 'stop' }]
                              })
      end
    end
    let(:models) { [{ id: 'sample', max_model_len: 8192 }] }
    let(:raw_instances) { { primary: { endpoint: 'http://fixture.invalid:8000', models: { 'sample' => dialect(false) } } } }
    let(:request) do
      Legion::Extensions::Llm::Canonical::Request.build(
        messages: [], metadata: { model: 'sample' },
        thinking: Legion::Extensions::Llm::Canonical::Thinking::Config.build(enabled: true, budget: 1024)
      )
    end

    def dialect(value)
      { provider_capabilities: { thinking_token_budget: value } }
    end

    def chat
      registry.snapshot.lanes_for(instance_key: key(:primary)).find { |lane| lane.operation == :chat }
    end

    def handle
      chat.callable_handle
    end

    def verify_budget(lease, native)
      result = lease.callable.chat(request.messages, model: 'sample', thinking: request.thinking, params: request.params)
      expect(result).to be_a(Legion::Extensions::Llm::Canonical::Response)
      payload = budget_wires.last
      fields = [payload[:thinking_token_budget], payload.dig(:chat_template_kwargs, :thinking_budget)]
      expect(fields).to eq(native ? [1024, nil] : [nil, 1024])
    end

    def change_binding(enabled)
      previous = handle
      previous_token = claims.last
      first = previous.acquire
      waiting = previous.acquire
      verify_budget(first, !enabled)
      yield
      verify_budget(first, !enabled)
      runner.refresh
      expect(handle).to equal(previous)
      verify_budget(first, !enabled)
      runner.remove_all_instances
      expect(registry.snapshot.instance(instance_key: key(:primary))).to be_nil
      expect(previous.state).to eq(:retiring)
      runner.refresh
      expect(registry.snapshot.instance(instance_key: key(:primary)).availability.state).to eq(:available)
      expect(handle).not_to equal(previous)
      expect(claims.last.publisher_token_id).not_to eq(previous_token.publisher_token_id)
      expect { previous.acquire }.to raise_error(Legion::Extensions::Llm::Inventory::Errors::StaleCallableError)
      current = handle.acquire
      verify_budget(current, enabled)
      first.release
      expect(waiting.callable).not_to be_disconnected
      verify_budget(waiting, !enabled)
      waiting.release
      expect(previous.state).to eq(:disposed)
      expect(waiting.callable).to be_disconnected
      expect(current.callable).not_to be_disconnected
    ensure
      [first, waiting, current].compact.each { |lease| lease.release unless lease.released? }
    end

    it 'captures replaced configuration through native remove and reclaim without changing physical identity' do
      runner.refresh
      initial = chat.instance_key
      [true, false].each do |enabled|
        change_binding(enabled) do
          raw_instances[:primary] = raw_instances[:primary].merge(models: { 'sample' => dialect(enabled) })
        end
        expect(chat.instance_key).to eq(initial)
      end
      expect(chat.instance_key.physical_id).to eq(initial.physical_id)
    end

    it 'keeps old leases admitted while native remove and reclaim captures in-place changes' do
      runner.refresh
      initial = chat.instance_key
      [true, false].each do |enabled|
        change_binding(enabled) do
          raw_instances[:primary][:models]['sample'][:provider_capabilities][:thinking_token_budget] = enabled
        end
        expect(chat.instance_key).to eq(initial)
      end
      expect(chat.instance_key.physical_id).to eq(initial.physical_id)
    end

    it 'captures model settings before catalog access and updates them only on native reclaim' do
      capabilities = raw_instances[:primary][:models]['sample'][:provider_capabilities]
      allow(runner).to receive(:fetch_raw_models) do
        capabilities[:thinking_token_budget] = true
        models
      end
      runner.refresh
      original = handle.acquire
      verify_budget(original, false)
      runner.remove_all_instances
      runner.refresh
      current = handle.acquire
      verify_budget(current, true)
      expect(current.callable).not_to equal(original.callable)
    ensure
      original&.release
      current&.release
    end

    it 'keeps the handle across unrelated changes, key types, and model ordering without mutating settings' do
      instance = raw_instances[:primary]
      instance[:models] = { 'sample' => dialect(true), alternate: dialect(true) }
      runner.refresh
      previous = handle
      instance[:models] = { 'alternate' => dialect(true), sample: { 'provider_capabilities' => { 'thinking_token_budget' => true } } }
      instance[:models][:sample][:enable_tools] = false
      expected = Legion::Extensions::Llm::Utils.deep_dup(instance[:models])
      runner.refresh
      expect(handle).to equal(previous)
      expect(instance[:models]).to eq(expected)
      expect(instance[:models][:sample]['provider_capabilities']).not_to be_frozen
    end

    it 'keeps physical identity independent of configured thinking policy' do
      base = { vllm_api_base: 'http://helios:8001', vllm_api_key: 'sk-helios' }
      [nil, {}, { sample: dialect(false) }, { sample: dialect('true') }, { sample: dialect(true) },
       { alternate: dialect(true) }].each do |entry|
        expect(runner.derive_physical_id(instance_cfg: base.merge(models: entry))).to eq(helios_physical_id)
      end
      expect(runner.method(:derive_physical_id).owner).to eq(Legion::Extensions::Llm::Discovery::Pipeline)
    end

  end

  # ── catalog_base_url / auth_token overrides, through derive_physical_id ────
  # instance_id is the operator's config NAME; physical_id is the derived
  # host:port(/ak:<digest>) (secondary, dedup/diagnostics only).

  describe 'physical id derivation (vLLM catalog + auth overrides)' do
    it 'derives host:port from the vllm_api_base key' do
      expect(apollo_physical_id).to eq('apollo:8000')
    end

    it 'derives host:port/ak:<digest> when the instance carries a vllm_api_key' do
      fingerprint = Digest::SHA256.hexdigest('sk-helios')[0, 6]
      expect(helios_physical_id).to eq("helios:8001/ak:#{fingerprint}")
    end
  end

  # Identity is the config name, so two config names sharing one endpoint stay
  # distinct instances — the physical id is dedup/diagnostics, never identity.
  describe 'two config names sharing one endpoint' do
    let(:raw_instances) do
      {
        apollo: { vllm_api_base: 'http://apollo:8000', tier: :local },
        apollo_embed: { vllm_api_base: 'http://apollo:8000', tier: :local }
      }
    end

    it 'claims both config names as distinct instances' do
      runner.refresh

      claimed = registry.snapshot.each_instance.map { |record| record.instance_key.instance_id }.sort
      expect(claimed).to eq(%w[apollo apollo_embed])
      expect(registry.snapshot.instance(instance_key: key(:apollo)).availability.state).to eq(:available)
      expect(registry.snapshot.instance(instance_key: key(:apollo_embed)).availability.state).to eq(:available)
    end

    it 'derives the same physical_id for both but keeps them independently available' do
      runner.refresh

      apollo = registry.snapshot.instance(instance_key: key(:apollo))
      apollo_embed = registry.snapshot.instance(instance_key: key(:apollo_embed))
      expect(apollo.instance_key.physical_id).to eq(apollo_embed.instance_key.physical_id)
      expect(apollo.instance_key).not_to eq(apollo_embed.instance_key)
    end
  end

  # D16: a programming error in the discovery path must fail loud —
  # swallowing it to [] publishes ZERO offerings and makes an activated
  # instance invisible to the coordinator.
  # V3: a network/runtime fetch failure is a typed CatalogFetchFailure —
  # NOT an empty catalog. The old fail-to-[] conflation let a transient
  # timeout replace a live instance's published offerings with zero.
  describe 'D16/V3 loud discovery failures' do
    let(:cfg) { { vllm_api_base: 'http://apollo:8000', tier: :local } }

    it 're-raises a programming error from offering-building' do
      allow(runner).to receive(:build_offering_draft).and_raise(NameError, 'uninitialized constant Foo')

      expect { runner.build_offerings(instance_cfg: cfg, instance_key: key(:apollo)) }
        .to raise_error(NameError)
    end

    it 'raises CatalogFetchFailure for a network error (Faraday) instead of returning []' do
      allow(runner).to receive(:fetch_raw_models).and_raise(Faraday::ConnectionFailed, 'connection refused')

      expect { runner.build_offerings(instance_cfg: cfg, instance_key: key(:apollo)) }
        .to raise_error(Legion::Extensions::Llm::Vllm::Runners::Discovery::CatalogFetchFailure, /Faraday::ConnectionFailed/)
    end

    it 'raises CatalogFetchFailure for a non-2xx catalog response' do
      # The before-block stubs fetch_raw_models to a canned catalog — restore
      # the real method so the Faraday layer (and the status check) runs.
      allow(runner).to receive(:fetch_raw_models).and_call_original
      response = Struct.new(:status, :body).new(500, '{"error": "boom"}')
      conn = instance_double(Faraday::Connection, get: response)
      allow(runner).to receive(:build_connection).and_return(conn)

      expect { runner.fetch_raw_models(instance_cfg: cfg) }
        .to raise_error(Legion::Extensions::Llm::Vllm::Runners::Discovery::CatalogFetchFailure, /HTTP 500/)
    end

    it 'keeps a published snapshot when the catalog fetch fails on an active instance' do
      runner.refresh
      expect(registry.snapshot.instance(instance_key: key(:apollo)).availability.state).to eq(:available)
      published = registry.snapshot.lanes_for(instance_key: key(:apollo))
      sequence = registry.snapshot.publication_status(instance_key: key(:apollo)).published_sequence
      publisher = runner.publisher
      replacements = []
      allow(publisher).to receive(:replace_instance_snapshot) { |**kwargs| replacements << kwargs }

      allow(runner).to receive(:fetch_raw_models).and_raise(Faraday::TimeoutError, 'timed out')
      runner.refresh

      expect(replacements).to be_empty
      expect(registry.snapshot.lanes_for(instance_key: key(:apollo))).to eq(published)
      expect(registry.snapshot.publication_status(instance_key: key(:apollo)).published_sequence)
        .to eq(sequence)
      expect(registry.snapshot.instance(instance_key: key(:apollo)).availability.state).to eq(:available)
    end

    it 'does not activate an instance when the claim-time fetch fails' do
      allow(runner).to receive(:fetch_raw_models).and_raise(Faraday::ConnectionFailed, 'connection refused')

      runner.refresh

      # Health is ready, but the instance must NOT activate from a failed
      # observation — it stays :initializing until a successful fetch.
      expect(registry.snapshot.publication_status(instance_key: key(:apollo)).state).to eq(:initializing)
      expect(registry.snapshot.instance(instance_key: key(:apollo))).to be_nil
    end

    it 'activates on the next tick once the catalog fetch succeeds again' do
      allow(runner).to receive(:fetch_raw_models).and_raise(Faraday::ConnectionFailed, 'connection refused')
      runner.refresh
      expect(registry.snapshot.publication_status(instance_key: key(:apollo)).state).to eq(:initializing)

      allow(runner).to receive(:fetch_raw_models).and_return(models)
      runner.refresh

      expect(registry.snapshot.instance(instance_key: key(:apollo)).availability.state).to eq(:available)
    end
  end

  # ── Actor periodicity (D9) ─────────────────────────────────────────────────

  describe 'actor periodicity (D9)' do
    let(:actor) { Legion::Extensions::Llm::Vllm::Actor::Discovery.new }

    it 'reads the registered discovery interval' do
      expect(actor.time).to eq(300)
    end

    it 'honors an operator-configured interval' do
      settings_tree[:discovery] = { interval_seconds: 45 }
      expect(actor.time).to eq(45)
    end

    it 'falls back to the registered default (never nil) when the interval is invalid' do
      settings_tree[:discovery] = { interval_seconds: 0 }
      expect(actor.time).to eq(300)

      settings_tree[:discovery] = { interval_seconds: nil }
      expect(actor.time).to eq(300)
    end
  end
end
