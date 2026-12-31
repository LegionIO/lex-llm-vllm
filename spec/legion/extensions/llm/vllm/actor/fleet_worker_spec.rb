# frozen_string_literal: true

require 'spec_helper'

module Legion
  module Extensions
    module Actors
      unless const_defined?(:Subscription, false)
        class Subscription
          def initialize(*) = true
        end
      end
    end
  end
end

require 'legion/extensions/llm/vllm/actors/fleet_worker'

RSpec.describe Legion::Extensions::Llm::Vllm::Actor::FleetWorker do
  subject(:actor) { described_class.new }

  it 'uses Legion logging helpers for actor logging' do
    expect(described_class.ancestors).to include(Legion::Logging::Helper)
  end

  it 'resolves runner_class to the concrete runner module (Subscription .send requires an object)' do
    expect(actor.runner_class).to eq(Legion::Extensions::Llm::Vllm::Runners::FleetWorker)
    expect(actor.runner_function).to eq('handle_fleet_request')
    expect(actor.use_runner?).to be(false)
  end

  it 'preserves programming errors while evaluating fleet enablement' do
    allow(Legion::Extensions::Llm::Vllm).to receive(:discover_instances).and_raise(NoMethodError, 'configuration defect')
    expect { actor.enabled? }.to raise_error(NoMethodError, 'configuration defect')
  end

  it 'is enabled only when at least one provider instance responds to fleet requests' do
    allow(Legion::Extensions::Llm::Vllm).to receive(:discover_instances)
      .and_return(local: { fleet: { respond_to_requests: true } })

    expect(actor.enabled?).to be(true)
  end
end
