defmodule Propagator.Belief do
  @moduledoc """
  An epistemic belief value following Winter's Lojban-inspired categories.

  Wraps a raw value with metadata about *how* and *how confidently* it is known.
  Stored as the value in Network BeliefCells — the JTMS tracks *whether* the
  belief is active, while this struct tracks its epistemological character.

  ## Epistemic types (from Winter / Lojban)

    - `:djuno` (to know)      — ground truth from direct observation.
      Sensor readings, timestamps. Confidence 90–100.

    - `:jimpe` (to understand) — structural inference via rules.
      Derived by Datalog evaluation. Confidence 70–90.

    - `:jinvi` (to opine)     — evidence-based opinion.
      Bayesian fusion, heuristic estimates. Confidence 40–70.

    - `:krici` (to believe)   — axiomatic commitment without direct evidence.
      Behavioral constraints like "never bright after midnight". No confidence
      score — these are policy, not probability.
  """

  @type epistemic_type :: :djuno | :jimpe | :jinvi | :krici

  @type t :: %__MODULE__{
          value: term(),
          epistemic_type: epistemic_type(),
          confidence: number() | nil,
          source: atom() | String.t(),
          timestamp: integer()
        }

  @enforce_keys [:value, :epistemic_type, :source]
  defstruct [:value, :epistemic_type, :confidence, :source, :timestamp]

  @doc "Create a known fact (djuno) from direct observation."
  def know(value, source, confidence \\ 95) do
    %__MODULE__{
      value: value,
      epistemic_type: :djuno,
      confidence: confidence,
      source: source,
      timestamp: System.system_time(:second)
    }
  end

  @doc "Create an understood fact (jimpe) derived by rule evaluation."
  def understand(value, source, confidence \\ 80) do
    %__MODULE__{
      value: value,
      epistemic_type: :jimpe,
      confidence: confidence,
      source: source,
      timestamp: System.system_time(:second)
    }
  end

  @doc "Create an opinion (jinvi) from evidence-based inference."
  def opine(value, source, confidence) do
    %__MODULE__{
      value: value,
      epistemic_type: :jinvi,
      confidence: confidence,
      source: source,
      timestamp: System.system_time(:second)
    }
  end

  @doc "Create an axiomatic belief (krici) — policy without evidence."
  def believe(value, source) do
    %__MODULE__{
      value: value,
      epistemic_type: :krici,
      confidence: nil,
      source: source,
      timestamp: System.system_time(:second)
    }
  end

  @doc "Extract the raw value from a belief (or pass through non-belief values)."
  def unwrap(%__MODULE__{value: v}), do: v
  def unwrap(other), do: other
end
