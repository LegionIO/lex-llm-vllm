# frozen_string_literal: true

require 'legion/extensions/llm/discovery/pipeline'
require 'legion/extensions/llm/vllm/helpers/discovery'

module Legion
  module Extensions
    module Llm
      module Vllm
        module Runners
          # The native local timer calls the inherited refresh operation. Provider
          # hooks live on their helper owner, outside directly registered jobs.
          module Discovery
            include Legion::Extensions::Helpers::Lex
            include Legion::Extensions::Llm::Discovery::Pipeline
            include Legion::Extensions::Llm::Vllm::Helpers::Discovery
            include Legion::Extensions::Llm::Vllm::Helpers::InstanceBinding
          end
        end
      end
    end
  end
end
