defmodule Propagator.AgentTest do
  @moduledoc """
  End-to-end BDI agent cycle tests.

  Exercises the full Perceive → Propagate → Deliberate → Act → Reflect loop
  with a mock Home Assistant and Soufflé Datalog rule evaluation.

  Tagged `:souffle` — tests skip if Soufflé is not installed.
  """

  use ExUnit.Case, async: false

  alias Propagator.{Agent, Belief, MockHA}

  @moduletag :souffle

  setup do
    case System.find_executable("souffle") do
      nil ->
        IO.puts("⚠ Soufflé not available — skipping agent test")
        {:ok, souffle: false}

      _ ->
        {:ok, ha} = MockHA.start_link()
        rules_path = Path.join([File.cwd!(), "priv", "rules", "home.dl"])

        {:ok, agent} =
          Agent.start_link(
            mock_ha: ha,
            rules_path: rules_path,
            rooms: [:kitchen, :bedroom],
            tick_ms: 0
          )

        {:ok, agent: agent, ha: ha, souffle: true}
    end
  end

  describe "perceive" do
    test "sensor events become :djuno beliefs in the network", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      # Simulate a temperature reading
      MockHA.simulate_event(ctx.ha, "sensor.kitchen_temperature", %{"state" => "72"})

      # Run one BDI cycle
      Agent.tick(ctx.agent)

      # The cell should have a Belief value
      value = Agent.read_cell(ctx.agent, {:kitchen, :temperature})
      assert %Belief{epistemic_type: :djuno, value: 72.0, source: :ha_sensor} = value
    end

    test "occupancy sensor is perceived correctly", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      MockHA.simulate_event(ctx.ha, "binary_sensor.kitchen_occupancy", %{"state" => "on"})
      Agent.tick(ctx.agent)

      value = Agent.read_cell(ctx.agent, {:kitchen, :occupancy})
      assert %Belief{epistemic_type: :djuno, value: true} = value
    end

    test "absent sensors result in :nothing", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      # No events simulated for bedroom
      Agent.tick(ctx.agent)

      value = Agent.read_cell(ctx.agent, {:bedroom, :temperature})
      assert value == :nothing
    end
  end

  describe "propagate (Datalog)" do
    test "occupied room derives should_light_on as :jimpe belief", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      # Kitchen is occupied
      MockHA.simulate_event(ctx.ha, "binary_sensor.kitchen_occupancy", %{"state" => "on"})
      Agent.tick(ctx.agent)

      value = Agent.read_cell(ctx.agent, {:kitchen, :lights_on})
      assert %Belief{epistemic_type: :jimpe, value: true, source: :datalog} = value
    end

    test "unoccupied room does not derive lights_on", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      # Bedroom has temperature but no occupancy
      MockHA.simulate_event(ctx.ha, "sensor.bedroom_temperature", %{"state" => "72"})
      Agent.tick(ctx.agent)

      value = Agent.read_cell(ctx.agent, {:bedroom, :lights_on})
      assert value == :nothing
    end

    test "hot occupied room derives should_cool", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      MockHA.simulate_event(ctx.ha, "binary_sensor.kitchen_occupancy", %{"state" => "on"})
      MockHA.simulate_event(ctx.ha, "sensor.kitchen_temperature", %{"state" => "80"})
      Agent.tick(ctx.agent)

      value = Agent.read_cell(ctx.agent, {:kitchen, :cooling_on})
      assert %Belief{epistemic_type: :jimpe, value: true} = value
    end

    test "cold occupied room derives should_heat", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      MockHA.simulate_event(ctx.ha, "binary_sensor.bedroom_occupancy", %{"state" => "on"})
      MockHA.simulate_event(ctx.ha, "sensor.bedroom_temperature", %{"state" => "62"})
      Agent.tick(ctx.agent)

      value = Agent.read_cell(ctx.agent, {:bedroom, :heating_on})
      assert %Belief{epistemic_type: :jimpe, value: true} = value
    end
  end

  describe "deliberate + act" do
    test "lights turn on when room becomes occupied", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      MockHA.simulate_event(ctx.ha, "binary_sensor.kitchen_occupancy", %{"state" => "on"})
      Agent.tick(ctx.agent)

      actions = MockHA.get_action_log(ctx.ha)

      assert Enum.any?(actions, fn action ->
        action.domain == "light" and
          action.service == "turn_on" and
          action.data["entity_id"] == "light.kitchen"
      end)
    end

    test "cooling activates for hot occupied room", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      MockHA.simulate_event(ctx.ha, "binary_sensor.kitchen_occupancy", %{"state" => "on"})
      MockHA.simulate_event(ctx.ha, "sensor.kitchen_temperature", %{"state" => "82"})
      Agent.tick(ctx.agent)

      actions = MockHA.get_action_log(ctx.ha)

      assert Enum.any?(actions, fn action ->
        action.domain == "climate" and
          action.service == "set_hvac_mode" and
          action.data["hvac_mode"] == "cool"
      end)
    end
  end

  describe "belief retraction across cycles" do
    test "lights turn off when occupancy is lost", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      # Cycle 1: kitchen occupied → lights on
      MockHA.simulate_event(ctx.ha, "binary_sensor.kitchen_occupancy", %{"state" => "on"})
      Agent.tick(ctx.agent)

      lights_on = Agent.read_cell(ctx.agent, {:kitchen, :lights_on})
      assert %Belief{value: true} = lights_on

      MockHA.clear_action_log(ctx.ha)

      # Cycle 2: kitchen no longer occupied → lights_on belief retracted
      MockHA.simulate_event(ctx.ha, "binary_sensor.kitchen_occupancy", %{"state" => "off"})
      Agent.tick(ctx.agent)

      lights_off = Agent.read_cell(ctx.agent, {:kitchen, :lights_on})
      assert lights_off == :nothing

      # Should have a turn_off action
      actions = MockHA.get_action_log(ctx.ha)

      assert Enum.any?(actions, fn action ->
        action.domain == "light" and
          action.service == "turn_off" and
          action.data["entity_id"] == "light.kitchen"
      end)
    end

    test "cooling stops when temperature drops", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      # Cycle 1: hot room
      MockHA.simulate_event(ctx.ha, "binary_sensor.kitchen_occupancy", %{"state" => "on"})
      MockHA.simulate_event(ctx.ha, "sensor.kitchen_temperature", %{"state" => "82"})
      Agent.tick(ctx.agent)

      assert %Belief{value: true} = Agent.read_cell(ctx.agent, {:kitchen, :cooling_on})

      # Cycle 2: temperature drops
      MockHA.simulate_event(ctx.ha, "sensor.kitchen_temperature", %{"state" => "72"})
      Agent.tick(ctx.agent)

      assert Agent.read_cell(ctx.agent, {:kitchen, :cooling_on}) == :nothing
    end
  end

  describe "epistemic provenance" do
    test "sensor readings carry :djuno type", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      MockHA.simulate_event(ctx.ha, "sensor.kitchen_temperature", %{"state" => "72"})
      Agent.tick(ctx.agent)

      belief = Agent.read_cell(ctx.agent, {:kitchen, :temperature})
      assert belief.epistemic_type == :djuno
      assert belief.confidence == 95
    end

    test "derived actuator beliefs carry :jimpe type", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      MockHA.simulate_event(ctx.ha, "binary_sensor.kitchen_occupancy", %{"state" => "on"})
      Agent.tick(ctx.agent)

      belief = Agent.read_cell(ctx.agent, {:kitchen, :lights_on})
      assert belief.epistemic_type == :jimpe
      assert belief.confidence == 80
    end
  end

  describe "inspect_state" do
    test "returns a snapshot of the agent state", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      MockHA.simulate_event(ctx.ha, "binary_sensor.kitchen_occupancy", %{"state" => "on"})
      Agent.tick(ctx.agent)

      snapshot = Agent.inspect_state(ctx.agent)

      assert snapshot.cycle_count == 1
      assert :kitchen in snapshot.rooms
      assert is_map(snapshot.cells)
      assert is_map(snapshot.last_derived)
    end
  end

  describe "multi-room scenarios" do
    test "different rooms get independent control", ctx do
      unless ctx[:souffle], do: flunk("Soufflé not available")

      # Kitchen: occupied and hot
      MockHA.simulate_event(ctx.ha, "binary_sensor.kitchen_occupancy", %{"state" => "on"})
      MockHA.simulate_event(ctx.ha, "sensor.kitchen_temperature", %{"state" => "80"})

      # Bedroom: occupied and cold
      MockHA.simulate_event(ctx.ha, "binary_sensor.bedroom_occupancy", %{"state" => "on"})
      MockHA.simulate_event(ctx.ha, "sensor.bedroom_temperature", %{"state" => "62"})

      Agent.tick(ctx.agent)

      # Both rooms should have lights
      assert %Belief{value: true} = Agent.read_cell(ctx.agent, {:kitchen, :lights_on})
      assert %Belief{value: true} = Agent.read_cell(ctx.agent, {:bedroom, :lights_on})

      # Kitchen should cool, not heat
      assert %Belief{value: true} = Agent.read_cell(ctx.agent, {:kitchen, :cooling_on})
      assert Agent.read_cell(ctx.agent, {:kitchen, :heating_on}) == :nothing

      # Bedroom should heat, not cool
      assert %Belief{value: true} = Agent.read_cell(ctx.agent, {:bedroom, :heating_on})
      assert Agent.read_cell(ctx.agent, {:bedroom, :cooling_on}) == :nothing
    end
  end
end
