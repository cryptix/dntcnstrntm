defmodule Propagator.DatalogTest do
  @moduledoc """
  Tests for the Soufflé Datalog integration layer.

  These tests require `souffle` to be installed and on the PATH.
  Tests are tagged `:souffle` and will skip if Soufflé is unavailable.
  """

  use ExUnit.Case, async: true

  alias Propagator.Datalog

  setup do
    case System.find_executable("souffle") do
      nil -> {:ok, souffle: false}
      _ -> {:ok, souffle: true}
    end
  end

  describe "generate_facts/1" do
    test "generates fact declarations from a map" do
      facts = Datalog.generate_facts(%{
        "occupied" => [["kitchen"], ["bedroom"]],
        "temperature" => [["kitchen", 78]]
      })

      assert facts =~ "occupied(\"kitchen\")."
      assert facts =~ "occupied(\"bedroom\")."
      assert facts =~ "temperature(\"kitchen\", 78)."
    end

    test "handles empty fact map" do
      assert Datalog.generate_facts(%{}) == ""
    end

    test "encodes different value types" do
      facts = Datalog.generate_facts(%{
        "sensor" => [["room1", 72], ["room2", 68]]
      })

      assert facts =~ "sensor(\"room1\", 72)."
      assert facts =~ "sensor(\"room2\", 68)."
    end
  end

  describe "parse_output/1" do
    test "parses Soufflé -D- output format" do
      output = """
      ---------------
      should_light_on
      ===============
      kitchen
      bedroom
      ---------------
      should_cool
      ===============
      kitchen
      """

      result = Datalog.parse_output(output)

      assert result["should_light_on"] == [["kitchen"], ["bedroom"]]
      assert result["should_cool"] == [["kitchen"]]
    end

    test "parses multi-column relations" do
      output = """
      ---------------
      needs_attention
      ===============
      kitchen\ttoo_hot
      bedroom\ttoo_cold
      """

      result = Datalog.parse_output(output)

      assert result["needs_attention"] == [["kitchen", "too_hot"], ["bedroom", "too_cold"]]
    end

    test "handles empty output" do
      assert Datalog.parse_output("") == %{}
    end

    test "handles relation with no rows" do
      output = """
      ---------------
      should_cool
      ===============
      """

      result = Datalog.parse_output(output)
      assert result["should_cool"] == []
    end

    test "decodes numeric values" do
      output = """
      ---------------
      temperature
      ===============
      kitchen\t78
      bedroom\t65
      """

      result = Datalog.parse_output(output)
      assert result["temperature"] == [["kitchen", 78], ["bedroom", 65]]
    end
  end

  describe "evaluate/2" do
    @tag :souffle
    test "runs Soufflé and returns derived relations", %{souffle: souffle} do
      unless souffle, do: flunk("Soufflé not available")

      rules_path = Path.join([File.cwd!(), "priv", "rules", "home.dl"])

      facts = Datalog.generate_facts(%{
        "occupied" => [["kitchen"]],
        "temperature" => [["kitchen", 78], ["bedroom", 65]]
      })

      assert {:ok, derived} = Datalog.evaluate(rules_path, facts)

      # Kitchen is occupied → lights should be on
      assert Enum.any?(derived["should_light_on"] || [], fn tuple ->
        hd(tuple) == "kitchen"
      end)

      # Kitchen is occupied and hot → should cool
      assert Enum.any?(derived["should_cool"] || [], fn tuple ->
        hd(tuple) == "kitchen"
      end)

      # Bedroom is not occupied → no cooling even though cold
      refute Enum.any?(derived["should_heat"] || [], fn tuple ->
        hd(tuple) == "bedroom"
      end)
    end

    @tag :souffle
    test "returns error on invalid Datalog", %{souffle: souffle} do
      unless souffle, do: flunk("Soufflé not available")

      # Write a temporary invalid rules file
      tmp = Path.join(System.tmp_dir!(), "bad_rules_#{:erlang.unique_integer([:positive])}.dl")

      try do
        File.write!(tmp, "this is not valid datalog!!!")
        assert {:error, _reason} = Datalog.evaluate(tmp, "")
      after
        File.rm(tmp)
      end
    end

    @tag :souffle
    test "comfort detection with good conditions", %{souffle: souffle} do
      unless souffle, do: flunk("Soufflé not available")

      rules_path = Path.join([File.cwd!(), "priv", "rules", "home.dl"])

      facts = Datalog.generate_facts(%{
        "occupied" => [["bedroom"]],
        "temperature" => [["bedroom", 72]],
        "humidity" => [["bedroom", 45]]
      })

      assert {:ok, derived} = Datalog.evaluate(rules_path, facts)

      assert Enum.any?(derived["comfortable"] || [], fn tuple ->
        hd(tuple) == "bedroom"
      end)
    end

    @tag :souffle
    test "attention needed for extreme conditions", %{souffle: souffle} do
      unless souffle, do: flunk("Soufflé not available")

      rules_path = Path.join([File.cwd!(), "priv", "rules", "home.dl"])

      facts = Datalog.generate_facts(%{
        "temperature" => [["garage", 90]],
        "humidity" => [["basement", 75]]
      })

      assert {:ok, derived} = Datalog.evaluate(rules_path, facts)

      assert Enum.any?(derived["needs_attention"] || [], fn [room, reason] ->
        room == "garage" and reason == "too_hot"
      end)

      assert Enum.any?(derived["needs_attention"] || [], fn [room, reason] ->
        room == "basement" and reason == "too_humid"
      end)
    end
  end
end
