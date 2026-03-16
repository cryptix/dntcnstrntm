defmodule Propagator.Datalog do
  @moduledoc """
  Soufflé Datalog integration — the slow, deliberate reasoning path.

  Follows Winter's pattern: generate a `.dl` file containing facts and rules,
  invoke the Soufflé CLI in interpreted mode, and parse the derived relations
  from stdout.

  The full program reloads from scratch each evaluation cycle — no incremental
  evaluation. This is intentional: it creates a clean "deliberation pause" and
  keeps reasoning inspectable.

  ## Usage

      facts = Datalog.generate_facts(beliefs)
      {:ok, derived} = Datalog.evaluate("priv/rules/home.dl", facts)
      # derived => %{"should_light_on" => [["kitchen"]], "should_cool" => []}
  """

  @doc """
  Generate Soufflé fact declarations from a map of named beliefs.

  Takes a map of `%{relation_name => [tuple]}` where each tuple is a list of
  values. Generates `.fact` lines in Soufflé syntax.

  ## Example

      generate_facts(%{
        "occupied" => [["kitchen"], ["bedroom"]],
        "temperature" => [["kitchen", 78], ["bedroom", 65]]
      })
      # => ~s(occupied("kitchen").\\noccupied("bedroom").\\ntemperature("kitchen", 78).\\n...)
  """
  def generate_facts(fact_map) when is_map(fact_map) do
    fact_map
    |> Enum.flat_map(fn {relation, tuples} ->
      Enum.map(tuples, fn tuple ->
        args = Enum.map_join(tuple, ", ", &encode_value/1)
        "#{relation}(#{args})."
      end)
    end)
    |> Enum.join("\n")
  end

  @doc """
  Run Soufflé on a rules file with the given facts content.

  Concatenates the rules file with the generated facts, writes to a temp file,
  invokes `souffle -D-`, and parses the tab-separated output.

  Returns `{:ok, %{relation => [tuple]}}` or `{:error, reason}`.
  """
  def evaluate(rules_path, facts_content) do
    rules = File.read!(rules_path)
    program = rules <> "\n// --- Generated facts ---\n" <> facts_content <> "\n"

    tmp_dir = System.tmp_dir!()
    tmp_file = Path.join(tmp_dir, "propagator_dl_#{:erlang.unique_integer([:positive])}.dl")

    try do
      File.write!(tmp_file, program)

      case System.cmd("souffle", ["-D-", tmp_file], stderr_to_stdout: true) do
        {output, 0} ->
          {:ok, parse_output(output)}

        {error_output, _code} ->
          {:error, String.trim(error_output)}
      end
    after
      File.rm(tmp_file)
    end
  end

  @doc """
  Parse Soufflé `-D-` stdout into a map of relation name => list of tuples.

  Soufflé outputs derived relations as blocks separated by `---------------`
  headers. Each block starts with the relation name, followed by tab-separated
  rows.

  ## Example output from Soufflé:

      ---------------
      should_light_on
      ===============
      kitchen
      ---------------
      should_cool
      ===============
      kitchen\t78
  """
  def parse_output(output) when is_binary(output) do
    output
    |> String.split("---------------\n")
    |> Enum.reject(&(&1 == "" or &1 == "\n"))
    |> Enum.reduce(%{}, fn block, acc ->
      case parse_relation_block(block) do
        {name, rows} -> Map.put(acc, name, rows)
        nil -> acc
      end
    end)
  end

  # --- Private helpers ---

  defp parse_relation_block(block) do
    lines = String.split(block, "\n", trim: true)

    case lines do
      [name | rest] ->
        # Drop everything up to and including the first "===============" (column header + separator)
        data_lines = drop_through_separator(rest)

        rows =
          data_lines
          |> Enum.reject(&(&1 == "===============" or String.starts_with?(&1, "---")))
          |> Enum.map(fn line ->
            line
            |> String.split("\t")
            |> Enum.map(&decode_value/1)
          end)

        {name, rows}

      _ ->
        nil
    end
  end

  defp drop_through_separator(lines) do
    case Enum.drop_while(lines, &(&1 != "===============")) do
      ["===============" | rest] -> rest
      _ -> []
    end
  end

  defp encode_value(v) when is_binary(v), do: ~s("#{v}")
  defp encode_value(v) when is_integer(v), do: Integer.to_string(v)
  defp encode_value(v) when is_float(v), do: Float.to_string(v)
  defp encode_value(v) when is_atom(v), do: ~s("#{v}")
  defp encode_value(true), do: "1"
  defp encode_value(false), do: "0"

  defp decode_value(s) do
    case Integer.parse(s) do
      {n, ""} ->
        n

      _ ->
        case Float.parse(s) do
          {f, ""} -> f
          _ -> s
        end
    end
  end
end
