# Run the same fixtures through each orchestration loop in separate processes.
TEST_ENGINE = if ENV['TEST_AGENT_ENGINE'] == 'v2'
  require_relative '../lib/agent_v2'
  AgentV2::Engine
else
  Agent::Runner
end
