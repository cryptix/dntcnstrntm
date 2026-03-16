defmodule Propagator.Agent do
  @moduledoc """
  A BDI (Belief-Desire-Intention) agent loop powered by Soufflé Datalog.

  Runs a tick-based cycle inspired by Winter's architecture: each tick, the
  agent perceives the world, evaluates Datalog rules, deliberates on actions,
  acts, and reflects on contradictions. The full Datalog program reloads from
  scratch each cycle — no incremental evaluation.

  ## BDI Cycle (each tick)

  1. **Perceive** — Read mock HA entity state → assert as `:djuno` (known)
     beliefs in the Network.

  2. **Propagate** — Generate Datalog facts from Network beliefs → run Soufflé
     → ingest derived relations as `:jimpe` (understood) beliefs.

  3. **Deliberate** — Read derived actuator beliefs → decide which HA service
     calls to make.

  4. **Act** — Execute service calls against mock HA.

  5. **Reflect** — Retract stale sensor beliefs, check for contradictions,
     log the cycle's reasoning trace.

  ## Configuration

    - `:mock_ha` — PID of the MockHA GenServer
    - `:rules_path` — path to the Soufflé `.dl` rules file
    - `:tick_ms` — cycle interval in milliseconds (default 5000)
    - `:rooms` — list of room name atoms (e.g. `[:kitchen, :bedroom]`)
    - `:sensor_mapping` — maps `{room, sensor_type}` to HA entity_id
    - `:actuator_mapping` — maps `{room, actuator_type}` to HA entity_id + service
  """

  use GenServer
  require Logger

  alias Propagator.{Belief, Datalog, MockHA, Network}

  defstruct [
    :network,
    :mock_ha,
    :rules_path,
    :tick_ms,
    :rooms,
    :sensor_mapping,
    :actuator_mapping,
    :cells,
    :cycle_count,
    :last_derived
  ]

  # --- Public API ---

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Run one BDI cycle manually (for testing without the timer)."
  def tick(agent) do
    GenServer.call(agent, :tick, 10_000)
  end

  @doc "Get the current state snapshot for inspection."
  def inspect_state(agent) do
    GenServer.call(agent, :inspect_state)
  end

  @doc "Get the Network PID for direct inspection."
  def network(agent) do
    GenServer.call(agent, :get_network)
  end

  @doc "Read a named cell's current value."
  def read_cell(agent, cell_name) do
    GenServer.call(agent, {:read_cell, cell_name})
  end

  # --- GenServer callbacks ---

  @impl true
  def init(opts) do
    mock_ha = Keyword.fetch!(opts, :mock_ha)
    rules_path = Keyword.fetch!(opts, :rules_path)
    rooms = Keyword.get(opts, :rooms, [:kitchen, :bedroom, :living_room])
    tick_ms = Keyword.get(opts, :tick_ms, 5_000)
    sensor_mapping = Keyword.get(opts, :sensor_mapping, default_sensor_mapping(rooms))
    actuator_mapping = Keyword.get(opts, :actuator_mapping, default_actuator_mapping(rooms))

    {:ok, network} = Network.new()

    # Create cells for each room's sensors and actuators
    cells = create_cells(network, rooms)

    state = %__MODULE__{
      network: network,
      mock_ha: mock_ha,
      rules_path: rules_path,
      tick_ms: tick_ms,
      rooms: rooms,
      sensor_mapping: sensor_mapping,
      actuator_mapping: actuator_mapping,
      cells: cells,
      cycle_count: 0,
      last_derived: %{}
    }

    # Start the tick timer if tick_ms > 0
    if tick_ms > 0 do
      :timer.send_interval(tick_ms, :tick)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:tick, _from, state) do
    state = run_cycle(state)
    {:reply, :ok, state}
  end

  def handle_call(:inspect_state, _from, state) do
    snapshot = %{
      cycle_count: state.cycle_count,
      cells: inspect_cells(state),
      last_derived: state.last_derived,
      rooms: state.rooms
    }

    {:reply, snapshot, state}
  end

  def handle_call(:get_network, _from, state) do
    {:reply, state.network, state}
  end

  def handle_call({:read_cell, cell_name}, _from, state) do
    case Map.fetch(state.cells, cell_name) do
      {:ok, cell_id} ->
        value = Network.read_cell(state.network, cell_id)
        {:reply, value, state}

      :error ->
        {:reply, {:error, :unknown_cell}, state}
    end
  end

  @impl true
  def handle_info(:tick, state) do
    state = run_cycle(state)
    {:noreply, state}
  end

  # --- BDI Cycle ---

  defp run_cycle(state) do
    state
    |> perceive()
    |> propagate()
    |> deliberate_and_act()
    |> reflect()
    |> Map.update!(:cycle_count, &(&1 + 1))
  end

  # 1. PERCEIVE: Read mock HA state → assert as :djuno beliefs
  defp perceive(state) do
    Enum.reduce(state.sensor_mapping, state, fn {{room, sensor_type}, entity_id}, acc ->
      case MockHA.get_state(acc.mock_ha, entity_id) do
        nil ->
          # No data from this sensor yet — retract any previous reading
          cell_name = cell_key(room, sensor_type)

          case Map.fetch(acc.cells, cell_name) do
            {:ok, cell_id} ->
              Network.retract_content(acc.network, cell_id, :ha_sensor)
              acc

            :error ->
              acc
          end

        ha_state ->
          cell_name = cell_key(room, sensor_type)

          case Map.fetch(acc.cells, cell_name) do
            {:ok, cell_id} ->
              value = extract_sensor_value(sensor_type, ha_state)
              belief = Belief.know(value, :ha_sensor)

              # Retract previous reading, then assert new one
              Network.retract_content(acc.network, cell_id, :ha_sensor)
              Network.add_content(acc.network, cell_id, belief, :ha_sensor)
              acc

            :error ->
              acc
          end
      end
    end)
  end

  # 2. PROPAGATE: Generate facts → run Soufflé → ingest derived facts
  defp propagate(state) do
    facts = generate_facts_from_beliefs(state)

    case Datalog.evaluate(state.rules_path, facts) do
      {:ok, derived} ->
        ingest_derived(state, derived)

      {:error, reason} ->
        Logger.warning("Datalog evaluation failed: #{reason}")
        state
    end
  end

  # 3. DELIBERATE + ACT: Read derived beliefs → execute HA service calls
  defp deliberate_and_act(state) do
    derived = state.last_derived

    # Lights
    light_on_rooms = Map.get(derived, "should_light_on", []) |> Enum.map(&hd/1)
    light_off_rooms = Map.get(derived, "should_light_off", []) |> Enum.map(&hd/1)

    Enum.each(light_on_rooms, fn room_str ->
      room = String.to_existing_atom(room_str)
      case Map.fetch(state.actuator_mapping, {room, :light}) do
        {:ok, entity_id} ->
          MockHA.call_service(state.mock_ha, "light", "turn_on", %{"entity_id" => entity_id})
        :error -> :ok
      end
    end)

    Enum.each(light_off_rooms, fn room_str ->
      room = String.to_existing_atom(room_str)
      case Map.fetch(state.actuator_mapping, {room, :light}) do
        {:ok, entity_id} ->
          MockHA.call_service(state.mock_ha, "light", "turn_off", %{"entity_id" => entity_id})
        :error -> :ok
      end
    end)

    # Cooling
    cool_rooms = Map.get(derived, "should_cool", []) |> Enum.map(&hd/1)

    Enum.each(cool_rooms, fn room_str ->
      room = String.to_existing_atom(room_str)
      case Map.fetch(state.actuator_mapping, {room, :climate}) do
        {:ok, entity_id} ->
          MockHA.call_service(state.mock_ha, "climate", "set_hvac_mode",
            %{"entity_id" => entity_id, "hvac_mode" => "cool"})
        :error -> :ok
      end
    end)

    # Heating
    heat_rooms = Map.get(derived, "should_heat", []) |> Enum.map(&hd/1)

    Enum.each(heat_rooms, fn room_str ->
      room = String.to_existing_atom(room_str)
      case Map.fetch(state.actuator_mapping, {room, :climate}) do
        {:ok, entity_id} ->
          MockHA.call_service(state.mock_ha, "climate", "set_hvac_mode",
            %{"entity_id" => entity_id, "hvac_mode" => "heat"})
        :error -> :ok
      end
    end)

    state
  end

  # 5. REFLECT: Retract stale derived beliefs, check contradictions
  defp reflect(state) do
    # Check for contradictions in any cell
    Enum.each(state.cells, fn {name, cell_id} ->
      case Network.read_cell(state.network, cell_id) do
        :contradiction ->
          Logger.warning("Contradiction detected in cell #{inspect(name)}")

        _ ->
          :ok
      end
    end)

    state
  end

  # --- Fact generation ---

  defp generate_facts_from_beliefs(state) do
    # Always declare all rooms so Datalog negation has a ground domain
    known_rooms = Enum.map(state.rooms, fn room -> [Atom.to_string(room)] end)

    fact_map =
      Enum.reduce(state.rooms, %{"known_room" => known_rooms}, fn room, acc ->
        room_str = Atom.to_string(room)

        # Occupancy → occupied(room)
        acc = case read_belief_value(state, cell_key(room, :occupancy)) do
          v when is_number(v) and v > 0 -> Map.update(acc, "occupied", [[room_str]], &[[room_str] | &1])
          true -> Map.update(acc, "occupied", [[room_str]], &[[room_str] | &1])
          _ -> acc
        end

        # Temperature → temperature(room, value)
        acc = case read_belief_value(state, cell_key(room, :temperature)) do
          v when is_number(v) -> Map.update(acc, "temperature", [[room_str, round(v)]], &[[room_str, round(v)] | &1])
          _ -> acc
        end

        # Humidity → humidity(room, value)
        acc = case read_belief_value(state, cell_key(room, :humidity)) do
          v when is_number(v) -> Map.update(acc, "humidity", [[room_str, round(v)]], &[[room_str, round(v)] | &1])
          _ -> acc
        end

        # Light level → light_level(room, lux)
        acc = case read_belief_value(state, cell_key(room, :light_level)) do
          v when is_number(v) -> Map.update(acc, "light_level", [[room_str, round(v)]], &[[room_str, round(v)] | &1])
          _ -> acc
        end

        acc
      end)

    Datalog.generate_facts(fact_map)
  end

  # --- Derived fact ingestion ---

  defp ingest_derived(state, derived) do
    # Store derived facts for deliberation
    state = %{state | last_derived: derived}

    # Ingest key derived relations as :jimpe beliefs into the Network
    Enum.reduce(state.rooms, state, fn room, acc ->
      room_str = Atom.to_string(room)

      # should_light_on → lights_on cell
      acc = ingest_actuator(acc, derived, "should_light_on", room_str, room, :lights_on, true)
      acc = ingest_actuator(acc, derived, "should_cool", room_str, room, :cooling_on, true)
      acc = ingest_actuator(acc, derived, "should_heat", room_str, room, :heating_on, true)

      # comfortable → comfortable cell
      acc = ingest_actuator(acc, derived, "comfortable", room_str, room, :comfortable, true)

      acc
    end)
  end

  defp ingest_actuator(state, derived, relation, room_str, room, cell_type, value) do
    cell_name = cell_key(room, cell_type)

    case Map.fetch(state.cells, cell_name) do
      {:ok, cell_id} ->
        tuples = Map.get(derived, relation, [])
        room_present = Enum.any?(tuples, fn tuple -> hd(tuple) == room_str end)

        if room_present do
          belief = Belief.understand(value, :datalog)
          Network.retract_content(state.network, cell_id, :datalog)
          Network.add_content(state.network, cell_id, belief, :datalog)
        else
          Network.retract_content(state.network, cell_id, :datalog)
        end

        state

      :error ->
        state
    end
  end

  # --- Cell creation ---

  defp create_cells(network, rooms) do
    sensor_types = [:occupancy, :temperature, :humidity, :light_level]
    actuator_types = [:lights_on, :cooling_on, :heating_on, :comfortable]

    Enum.reduce(rooms, %{}, fn room, acc ->
      cells =
        (sensor_types ++ actuator_types)
        |> Enum.map(fn type ->
          cell_id = Network.create_cell(network)
          {cell_key(room, type), cell_id}
        end)
        |> Map.new()

      Map.merge(acc, cells)
    end)
  end

  # --- Helpers ---

  defp cell_key(room, type), do: {room, type}

  defp read_belief_value(state, cell_name) do
    case Map.fetch(state.cells, cell_name) do
      {:ok, cell_id} ->
        case Network.read_cell(state.network, cell_id) do
          %Belief{value: v} -> v
          other -> other
        end

      :error ->
        :nothing
    end
  end

  defp extract_sensor_value(:occupancy, %{"state" => "on"}), do: true
  defp extract_sensor_value(:occupancy, %{"state" => "off"}), do: false
  defp extract_sensor_value(:occupancy, %{"state" => v}) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> v == "on" || v == "true"
    end
  end

  defp extract_sensor_value(_type, %{"state" => v}) when is_binary(v) do
    case Float.parse(v) do
      {f, ""} -> f
      _ ->
        case Integer.parse(v) do
          {n, ""} -> n
          _ -> v
        end
    end
  end

  defp extract_sensor_value(_type, %{"state" => v}), do: v
  defp extract_sensor_value(_type, v) when is_map(v), do: v
  defp extract_sensor_value(_type, _), do: :nothing

  defp inspect_cells(state) do
    Map.new(state.cells, fn {name, cell_id} ->
      value = Network.read_cell(state.network, cell_id)
      {name, value}
    end)
  end

  defp default_sensor_mapping(rooms) do
    Enum.flat_map(rooms, fn room ->
      name = Atom.to_string(room)

      [
        {{room, :occupancy}, "binary_sensor.#{name}_occupancy"},
        {{room, :temperature}, "sensor.#{name}_temperature"},
        {{room, :humidity}, "sensor.#{name}_humidity"},
        {{room, :light_level}, "sensor.#{name}_light_level"}
      ]
    end)
    |> Map.new()
  end

  defp default_actuator_mapping(rooms) do
    Enum.flat_map(rooms, fn room ->
      name = Atom.to_string(room)

      [
        {{room, :light}, "light.#{name}"},
        {{room, :climate}, "climate.#{name}"}
      ]
    end)
    |> Map.new()
  end
end
