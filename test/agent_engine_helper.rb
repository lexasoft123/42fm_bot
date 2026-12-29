# Run the same fixtures through each orchestration loop in separate processes.
TEST_ENGINE = if ENV['TEST_AGENT_ENGINE'] == 'v2'
  require_relative '../lib/agent_v2'
  AgentV2::Engine
else
  Agent::Runner
end

# Legacy parity fixtures script the execution conversation. Negotiate the
# fixture tools in one provider round before replaying those same responses.
module FixtureDiscovery
  def self.reply(tools)
    return unless tools.one?
    definition = tools.first
    return unless (definition[:name] || definition.dig(:function, :name)) == 'load_tools'

    schema = definition[:input_schema] || definition.dig(:function, :parameters)
    input = { 'names' => schema.dig(:properties, 'names', :items, :enum) }
    return if input['names'] == ['load_skill']

    if definition[:name]
      { 'content' => [{ 'type' => 'tool_use', 'name' => 'load_tools', 'id' => 'discover', 'input' => input }] }
    else
      call = { 'type' => 'function', 'id' => 'discover', 'function' => { 'name' => 'load_tools', 'arguments' => input.to_json } }
      { 'choices' => [{ 'message' => { 'role' => 'assistant', 'tool_calls' => [call] } }] }
    end
  end
end
