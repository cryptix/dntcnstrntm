defmodule Propagator.MockHA do
  @moduledoc """
  A simulated Home Assistant instance for testing the BDI agent.

  Holds entity state (sensor values, light/HVAC states) and accepts service
  calls. Events accumulate between agent ticks — the agent reads the latest
  snapshot each cycle.

  ## Entity naming convention

  Follows Home Assistant's `domain.entity_name` pattern:
    - `"binary_sensor.kitchen_occupancy"` — presence sensor
    - `"sensor.kitchen_temperature"` — temperature reading
    - `"light.kitchen"` — controllable light
    - `"climate.kitchen"` — HVAC control

  ## Usage

      {:ok, ha} = MockHA.start_link()
      MockHA.simulate_event(ha, "sensor.kitchen_temperature", %{"state" => "72"})
      MockHA.call_service(ha, "light", "turn_on", %{"entity_id" => "light.kitchen"})
      MockHA.get_action_log(ha) #=> [%{domain: "light", service: "turn_on", ...}]
  """

  use GenServer

  # --- Public API ---

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Inject a state change event, as if a sensor reported new data."
  def simulate_event(ha, entity_id, new_state) when is_binary(entity_id) do
    GenServer.call(ha, {:simulate_event, entity_id, new_state})
  end

  @doc "Execute a service call (e.g. turn on a light). Logged for inspection."
  def call_service(ha, domain, service, data \\ %{}) do
    GenServer.call(ha, {:call_service, domain, service, data})
  end

  @doc "Get the current state of an entity."
  def get_state(ha, entity_id) do
    GenServer.call(ha, {:get_state, entity_id})
  end

  @doc "Get all entity states."
  def get_all_states(ha) do
    GenServer.call(ha, :get_all_states)
  end

  @doc "Get the log of all service calls made by the agent."
  def get_action_log(ha) do
    GenServer.call(ha, :get_action_log)
  end

  @doc "Clear the action log."
  def clear_action_log(ha) do
    GenServer.call(ha, :clear_action_log)
  end

  # --- GenServer callbacks ---

  @impl true
  def init(_opts) do
    {:ok,
     %{
       entities: %{},
       action_log: []
     }}
  end

  @impl true
  def handle_call({:simulate_event, entity_id, new_state}, _from, state) do
    entities = Map.put(state.entities, entity_id, new_state)
    {:reply, :ok, %{state | entities: entities}}
  end

  def handle_call({:call_service, domain, service, data}, _from, state) do
    entry = %{
      domain: domain,
      service: service,
      data: data,
      timestamp: System.system_time(:second)
    }

    # Apply the service call to entity state where applicable
    entities = apply_service(state.entities, domain, service, data)

    {:reply, :ok,
     %{state | action_log: [entry | state.action_log], entities: entities}}
  end

  def handle_call({:get_state, entity_id}, _from, state) do
    {:reply, Map.get(state.entities, entity_id), state}
  end

  def handle_call(:get_all_states, _from, state) do
    {:reply, state.entities, state}
  end

  def handle_call(:get_action_log, _from, state) do
    {:reply, Enum.reverse(state.action_log), state}
  end

  def handle_call(:clear_action_log, _from, state) do
    {:reply, :ok, %{state | action_log: []}}
  end

  # --- Service application ---

  defp apply_service(entities, "light", "turn_on", %{"entity_id" => eid}) do
    Map.update(entities, eid, %{"state" => "on"}, &Map.put(&1, "state", "on"))
  end

  defp apply_service(entities, "light", "turn_off", %{"entity_id" => eid}) do
    Map.update(entities, eid, %{"state" => "off"}, &Map.put(&1, "state", "off"))
  end

  defp apply_service(entities, "climate", "set_hvac_mode", %{"entity_id" => eid, "hvac_mode" => mode}) do
    Map.update(entities, eid, %{"state" => mode}, &Map.put(&1, "state", mode))
  end

  defp apply_service(entities, _domain, _service, _data) do
    entities
  end
end
