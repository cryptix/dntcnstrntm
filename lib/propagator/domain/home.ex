defmodule Propagator.Domain.Home do
  @moduledoc """
  A multi-room home automation domain implemented as a `ValueInterface`.

  Unlike the Room domain (single room, propagator-based rules), this domain
  is designed for the BDI agent with Datalog rule evaluation. Cells hold
  `Propagator.Belief` structs with epistemic metadata.

  ## Architecture

  Sensors are set externally (by the Agent's perceive phase). Actuators are
  set by the Agent after Datalog evaluation. The Network + JTMS tracks belief
  provenance — which sensor readings support which actuator decisions.

  ## Rooms

  Configurable at creation time. Each room gets its own set of sensor and
  actuator cells, named as `{room_atom, type_atom}` tuples.
  """

  @behaviour Propagator.Domain.ValueInterface

  alias Propagator.Network

  defstruct [:net, :cells, :rooms]

  @sensor_types [:occupancy, :temperature, :humidity, :light_level]
  @actuator_types [:lights_on, :cooling_on, :heating_on]
  @derived_types [:comfortable]

  @impl true
  def cell_specs do
    # Return specs for default rooms — actual rooms configured at new/1
    for room <- [:kitchen, :bedroom, :living_room],
        {name, type, desc, unit} <- room_cell_specs(room) do
      %{name: name, type: type, description: desc, unit: unit}
    end
  end

  @impl true
  def rule_specs do
    [
      %{
        name: :datalog_lights,
        description: "Datalog: occupied(Room) → should_light_on(Room)",
        inputs: [:occupancy],
        outputs: [:lights_on]
      },
      %{
        name: :datalog_cooling,
        description: "Datalog: temperature > 76 ∧ occupied → should_cool",
        inputs: [:temperature, :occupancy],
        outputs: [:cooling_on]
      },
      %{
        name: :datalog_heating,
        description: "Datalog: temperature < 68 ∧ occupied → should_heat",
        inputs: [:temperature, :occupancy],
        outputs: [:heating_on]
      },
      %{
        name: :datalog_comfort,
        description: "Datalog: 68 ≤ temp ≤ 76 ∧ 30 ≤ humidity ≤ 60 ∧ occupied",
        inputs: [:temperature, :humidity, :occupancy],
        outputs: [:comfortable]
      }
    ]
  end

  @impl true
  def new do
    new([:kitchen, :bedroom, :living_room])
  end

  def new(rooms) when is_list(rooms) do
    {:ok, net} = Network.new()

    cells =
      Enum.reduce(rooms, %{}, fn room, acc ->
        room_cells =
          (@sensor_types ++ @actuator_types ++ @derived_types)
          |> Enum.map(fn type ->
            cell_id = Network.create_cell(net)
            {{room, type}, cell_id}
          end)
          |> Map.new()

        Map.merge(acc, room_cells)
      end)

    {:ok, %__MODULE__{net: net, cells: cells, rooms: rooms}}
  end

  @impl true
  def read(%__MODULE__{net: net, cells: cells}, cell_name) do
    case Map.fetch(cells, cell_name) do
      {:ok, cell_id} -> Network.read_cell(net, cell_id)
      :error -> {:error, :unknown_cell}
    end
  end

  @impl true
  def set(%__MODULE__{net: net, cells: cells}, cell_name, value, source) do
    case Map.fetch(cells, cell_name) do
      {:ok, cell_id} -> Network.add_content(net, cell_id, value, source)
      :error -> {:error, :unknown_cell}
    end
  end

  @impl true
  def retract(%__MODULE__{net: net, cells: cells}, cell_name, source) do
    case Map.fetch(cells, cell_name) do
      {:ok, cell_id} -> Network.retract_content(net, cell_id, source)
      :error -> {:error, :unknown_cell}
    end
  end

  @impl true
  def network(%__MODULE__{net: net}), do: net

  @impl true
  def cell_ids(%__MODULE__{cells: cells}), do: cells

  # --- Helpers ---

  defp room_cell_specs(room) do
    name = Atom.to_string(room)

    [
      {{room, :occupancy}, :sensor, "#{name} occupancy", nil},
      {{room, :temperature}, :sensor, "#{name} temperature", "°F"},
      {{room, :humidity}, :sensor, "#{name} humidity", "%"},
      {{room, :light_level}, :sensor, "#{name} light level", "lux"},
      {{room, :lights_on}, :actuator, "#{name} lights", nil},
      {{room, :cooling_on}, :actuator, "#{name} cooling", nil},
      {{room, :heating_on}, :actuator, "#{name} heating", nil},
      {{room, :comfortable}, :derived, "#{name} comfort", nil}
    ]
  end
end
