# Propagator

A constraint propagation network in Elixir/OTP. Cells hold lattice values, propagators wire them together, and information flows in all directions automatically. The long-term goal is a belief-tracking agent that can reason about *why* it believes things and retract gracefully when assumptions break.

Built on ideas from Radul & Sussman's propagator model and Forbus & de Kleer's *Building Problem Solvers*.

## Roadmap

### Phase 1: Cells & Propagators
The foundation. Cells are GenServers holding lattice values; propagators subscribe to cells and push derived values when inputs change. A `Lattice` behaviour makes cells polymorphic over value types.

- [x] `Lattice` behaviour with `merge/2`, `bottom/0`, `top/0`
- [x] `Number` lattice with contradiction detection
- [x] `Cell` GenServer — `read/1`, `add_content/2`, subscriber notifications
- [x] `Propagator` — subscribes to inputs, runs function, writes to outputs
- [x] `adder/3` and `multiplier/3` with bidirectional inference
- [x] Fahrenheit/Celsius converter (bidirectional, the classic test)
- [ ] Additional lattice types (booleans, intervals, sets with union)

### Phase 2: JTMS (Belief Tracking)
A Truth Maintenance System as its own GenServer. Nodes carry `:in`/`:out` labels and point to justifications `{informant, antecedents}`. Supports non-monotonic reasoning — believing X because Y is *out*.

- [x] JTMS GenServer with node/justification graph
- [x] `justify_node/3`, `assume_node/1`, `retract_assumption/1`
- [x] Label propagation (`:in` → check consequences, `:out` → check dependents)
- [x] Non-monotonic justifications (out-list support)

### Phase 3: TMS-backed Cells
Connect belief tracking to the propagator network. Cells hold `{value, node_ref}` pairs so every derived value carries a dependency chain. Retracting an assumption automatically "forgets" downstream values.

**Design note — the monotonicity tension.** Lattice cells only merge upward (values grow, never shrink). But real beliefs change: you stop caring about a topic, a source becomes unreliable. This phase has to resolve that tension head-on. The approach: `BeliefCell` does *not* use the lattice merge for its primary value. Instead it holds a set of `{value, tms_node}` pairs. The "current" value is derived from whichever pairs have their TMS node `:in`. When a belief is retracted, the pair's node goes `:out` and the value simply disappears from the active set — no downward merge needed. If all pairs go `:out`, the cell reverts to `:nothing`. This sidesteps the monotonicity conflict rather than fighting it.

**Design note — process topology.** Phases 1–2 use one GenServer per cell and one spawned process per propagator. That's clean for learning, but Phase 3 doubles the process count (TMS + cells + propagators). At hundreds of cells the message-passing overhead will thrash with cascading notifications before settling. The pragmatic fix: introduce a `Network` GenServer that holds all cells and propagators in plain maps, running the core propagation loop in a single process with in-memory data structures. The public API (`Cell.new/1`, `Cell.read/1`, etc.) stays the same. Reserve separate OTP processes for the outer agent layer only (perception, action, the BDI cycle in Phase 5). This sacrifices architectural purity but actually works at scale.

- [x] Consolidate cells + propagators behind a single `Network` GenServer
- [x] `BeliefCell` — cell content as `{value, tms_node}` pairs, active set derived from TMS labels
- [x] Propagators create JTMS justifications alongside values
- [x] Retraction cascades through network via TMS `:out` labels
- [x] Dependency-directed backtracking

### Phase 4: Constraint Solver
Define a `Solver` behaviour so the solving strategy is pluggable. Build AC-3 behind it as a learning exercise (~30 lines), then move on. A hand-rolled backtracker with AC-3 falls over at ~50 variables or with global constraints (alldifferent, cumulative scheduling). The production path is Solverl bridging to MiniZinc — model constraints declaratively, MiniZinc compiles to Gecode/OR-Tools/Chuffed, and you get industrial-strength propagation and search for free. This split clarifies the architecture: OTP handles the reactive belief layer, the external solver handles combinatorial search.

The novel and interesting part is the *integration* — TMS-backed beliefs feeding constraints to a solver, with results flowing back as new beliefs carrying justification chains. That's where time is best spent.

- [x] `Solver` behaviour with `solve/1` returning assignments
- [x] Set-domain lattice type
- [x] AC-3 arc consistency (~30 lines: queue arcs, prune unsupported values, re-enqueue)
- [x] `Solver.AC3` — learning implementation behind the behaviour
- [x] Backtracking search over domain assignments
- [x] Example constraints: resource limits, topic caps, time budgets
- [ ] (Stretch) Solverl/MiniZinc adapter behind the same `Solver` behaviour

### Phase 5: BDI Agent Loop with Soufflé Datalog
A BDI (Belief-Desire-Intention) cycle using Soufflé Datalog as the rule engine, inspired by Winter's neurosymbolic architecture. The Network + JTMS serves as the belief store; Soufflé evaluates rules each tick; derived facts flow back as justified beliefs.

**Design note — JTMS is single-context.** The JTMS maintains one coherent worldview at a time. To compare "what if I pursue interest A vs B," you retract/reassert assumptions and wait for re-propagation each time. An ATMS handles multiple contexts simultaneously but is substantially harder to implement and the label management gets expensive. For this project, JTMS + retract/reassert is sufficient. If you hit the ceiling, consider snapshot/restore of the JTMS state before reaching for a full ATMS.

**Design note — epistemic categories.** Following Winter's Lojban-inspired model, beliefs carry an epistemic type: `:djuno` (known from direct observation), `:jimpe` (understood via rule inference), `:jinvi` (evidence-based opinion), or `:krici` (axiomatic commitment). This makes the system's reasoning inspectable and allows qualitatively different behavior based on *how* something is known. See `Propagator.Belief`.

**Design note — tick-based Datalog evaluation.** Like Winter, the full Datalog program reloads from scratch each cycle (no incremental evaluation). Facts are generated from the current Network state, Soufflé derives new relations, and results flow back as `:jimpe` beliefs. This creates a natural "deliberation pause" and keeps reasoning fully inspectable.

- [x] **Perceive** — read mock HA sensor state → assert as `:djuno` beliefs via JTMS assumptions
- [x] **Propagate** — generate Datalog facts → run Soufflé CLI → ingest derived relations as `:jimpe` beliefs
- [x] **Deliberate** — read derived actuator beliefs → decide HA service calls
- [x] **Act** — execute service calls against mock HA
- [x] **Reflect** — retract stale beliefs, check for contradictions
- [x] Epistemic belief model (`Propagator.Belief`) with Winter's four categories
- [x] Soufflé Datalog integration (`Propagator.Datalog`) — fact generation, CLI invocation, output parsing
- [x] Mock Home Assistant (`Propagator.MockHA`) — simulated sensors and actuators
- [x] Multi-room home domain (`Propagator.Domain.Home`) via `ValueInterface`
- [x] Editable Datalog rules (`priv/rules/home.dl`) — change behavior without recompiling
- [ ] Interactive interface (LiveView or CLI) for querying beliefs
- [ ] Real Home Assistant WebSocket integration (replace MockHA)

## Design Decisions

A record of known trade-offs, so future contributors understand why things are the way they are.

| Decision | Trade-off | Revisit when… |
|---|---|---|
| JTMS, not ATMS | Single worldview; must retract/reassert to compare alternatives | The agent loop needs simultaneous "what-if" comparison and snapshot/restore is too slow |
| `Network` GenServer (Phase 3) | Loses one-process-per-cell elegance; gains throughput | You need cells distributed across nodes, or fault-isolation per cell matters |
| `Solver` behaviour (Phase 4) | AC-3 for learning, external solver for production | Never — the behaviour abstraction costs nothing and keeps options open |
| `BeliefCell` as `{value, tms_node}` pairs | Sidesteps monotonicity; active set is a derived view | You need true lattice merge semantics on belief values (unlikely) |
| Soufflé CLI for Datalog (Phase 5) | External OS dependency; ~50–200ms per eval; no incremental; simplest integration | Evaluation latency matters (switch to in-process Datalog or fogfish/datalog) |
| Tick-based BDI cycle (Phase 5) | Full reload each cycle like Winter; simple mental model; less responsive than event-driven | Sensor-to-action latency matters (add fast-path event-driven propagators alongside slow Datalog path) |
| Epistemic categories (Phase 5) | Richer than binary beliefs; enables confidence-differentiated behavior; more complex belief model | You don't need differentiated confidence levels for your domain |

## References

- Radul, *Propagation Networks* (MIT thesis)
- Forbus & de Kleer, [*Building Problem Solvers*](https://qrg.northwestern.edu/BPS/readme.html) — Ch. 6 for JTMS
- [Solverl](https://github.com/bokner/solverl) — Elixir bridge to MiniZinc
- [Winter](https://bsky.app/profile/winter.razorgirl.diy) — Quinn Wilton's Bluesky bot using Soufflé Datalog + AT Protocol for neurosymbolic reasoning
- [Soufflé](https://souffle-lang.github.io/) — high-performance Datalog engine (required for Phase 5)

## Installation

```elixir
def deps do
  [
    {:propagator, "~> 0.1.0"}
  ]
end
```
