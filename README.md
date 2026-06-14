# SimCXL Extension & CEFE / PPU-APEX RTL

Open-source artifact for **PROSE-APEX: Causal Endpoint Admission for KV-Cache
Promotion over Non-Preemptive CXL** (to appear at HPCA 2027).

This release contains the two components named in the paper:

1. **SimCXL extension** (`simcxl_ext/`) — the model layer this work adds on top
   of the hardware-calibrated [SimCXL](docs/SIMCXL_EXTENSION.md) full-system CXL
   simulator: MMIO-ring modelling, per-VC endpoint queues, copy-engine
   scheduling, CXL.mem payload timing, the closed-form ordering / RPE model, and
   a software model of the PPU-APEX scoring datapath.
2. **CEFE / PPU-APEX RTL** (`rtl/`) — synthesizable SystemVerilog for the
   endpoint admission-scoring pipeline that the SimCXL model is cross-checked
   against (9-cycle admit, 4-cycle reject at 1 GHz).

It is a self-contained subset of the full PROSE-APEX repository; it depends only
on NumPy and Matplotlib (plus Icarus Verilog for RTL simulation).

## Why an endpoint, not just a better scorer

The CXL.mem payload path is **non-preemptive**: once a DMA descriptor enters the
endpoint payload queue, the bandwidth, copy-engine cycles, and queue slots it
took are already spent and cannot be reclaimed. Fetch-then-score stacks judge a
chunk only *after* its payload lands, so the verdict changes nothing — the
wasted bandwidth is **rejected-payload exposure (RPE)**, an *ordering* failure,
not a *ranking* one. **CEFE** (Causal Endpoint Front-End) binds the accept/reject
verdict *before* the payload path, driving RPE to zero, and is the one vantage
point that sees every tenant's queue at the instant of admission.

## Layout

```
artifact/
├── simcxl_ext/              SimCXL extension (Python package)
│   ├── simcxl_core.py         Inherited SimCXL timing / protocol constants
│   ├── endpoint_sim.py        Endpoint descriptor-burst simulator (admit/reject)
│   ├── cxl_admission_sim.py   Closed-form ordering / RPE model
│   ├── descriptor_batching.py CEFE BDB submission + per-descriptor admission
│   ├── cxl_queue_simulator.py Per-VC endpoint queue modelling
│   ├── multi_tenant.py        VC-WRR isolation + CFO accounting
│   └── io_utils.py            JSON / figure helpers
├── rtl/                     CEFE / PPU-APEX RTL (APEX datapath only)
│   ├── APEX_*.sv, ICG.sv      Synthesizable SystemVerilog + testbench
│   ├── Makefile               make sim / make synth
│   └── synth/                 SDC constraints + Genus/DC flow
├── experiments/             Reproduction drivers (one paper claim each)
│   ├── run_rpe_ordering.py      RPE = 0 vs fetch-then-score (Section 6.3)
│   ├── run_simcxl_multihost.py  Multi-host admission P99 (Section 5.5)
│   └── run_cfo_overlap.py       CFO read-port break-even (Section 6.3)
├── tests/                   pytest smoke tests (RPE zero, RTL cycle counts)
├── docs/
│   ├── ARCHITECTURE.md          Mechanisms in this release
│   └── SIMCXL_EXTENSION.md      Inherited-vs-added parameter table + sources
└── scripts/verify.sh        One-shot: pytest + RTL sim + all experiments
```

## Quick start

```bash
# 1. Python model + experiments
pip install -e .
python experiments/run_rpe_ordering.py       # CEFE holds zero RPE; FTS wastes 14-15 MB/step
python experiments/run_simcxl_multihost.py    # P99 18.7 ns (1 host) -> 290.7 ns (8 hosts)
python experiments/run_cfo_overlap.py         # CFO read load 1.68x -> 0.11x past break-even

# 2. RTL simulation (needs Icarus Verilog >= 11)
cd rtl && make sim                            # 5 PASS: 9-cycle admit, 4-cycle reject

# 3. Everything at once
bash scripts/verify.sh
```

## Reproduced claims

| Driver | Paper section | Claim | Reproduces |
|--------|---------------|-------|------------|
| `run_rpe_ordering.py` | §6.3 | CEFE holds zero RPE across 4–256 KiB chunks; FTS wastes 14,748–14,848 KiB/step | RPE = 0 at every granularity; FTS 14,720–14,848 KiB/step; admit 4.10/1.02/0.26/0.06 µs |
| `run_simcxl_multihost.py` | §5.5 | Per-VC arbitration holds P99 admission latency low under contention | P99 18.7 ns (1 host) → 290.7 ns (8 hosts); <1% of decode step |
| `run_cfo_overlap.py` | §6.3 | CFO payoff tracks overlap past a ~45% read-port break-even | read load 1.68× → 0.91/0.49/0.11× at 50/75/100% overlap; P99 1.73 → 0.57 ms |
| `rtl/ (make sim)` | §4, §6.4 | 9-cycle admit / 4-cycle reject at 1 GHz | 5/5 testbench tests pass |

All Python numbers above were produced by these drivers on this code.

## RTL: simulate and synthesize

```bash
cd rtl
make sim     # Icarus Verilog: compile + run the testbench (5 PASS expected)
make synth   # Cadence Genus / Synopsys DC — edit synth/synthesize_apex.tcl for your PDK
```

The paper synthesizes the datapath against the ASAP7 7 nm library at 1 GHz:
APEX scoring pipeline **0.100 mm²**, full endpoint **1.145 mm²**, ~216 KiB of
on-chip state.

### Dual-zone exact top-K network

The top-K selection module (`rtl/APEX_TOPK_HEAP.sv`) implements the O(1)-depth
dual-zone design described in the paper, replacing a conventional O(log K)
min-heap with a fixed-depth comparator network:

- **Eviction Zone (EZ):** 7-entry min-heap of depth 2, whose root is the
  global minimum and eviction target.
- **Safe Zone (SZ):** 18-entry flat register array with a 17-comparator
  combinational min-tree tracking `safe_min` (refreshed each idle cycle).
- **Three-branch admission:** Case 0 rejects below `ez_min`; Case 1 replaces
  within EZ via 2-level min-sift (0.45 ns); Case 2 demotes `safe_min` into EZ
  and inserts the new entry into SZ.

This guarantees exact top-K at O(1) depth with zero recall loss, closing
within a single 1 GHz cycle. Area overhead: ~0.003 mm² (19 comparators +
2 registers).

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the full invariant and
timing analysis.

> **Scope.** The RTL ships only the APEX admission-scoring datapath that the
> paper claims. The legacy PHT and QFC engines from earlier PROSE work are not
> part of PROSE-APEX and are excluded.

## Terminology

The authoritative expansions, used throughout, are **CEFE = Causal Endpoint
Front-End** and **PCM = Payload Commitment Mechanism** (per the paper). Earlier
drafts used different wordings; this release standardizes on the paper's.

## Requirements

- Python ≥ 3.9, NumPy ≥ 1.20, Matplotlib ≥ 3.5
- Icarus Verilog ≥ 11 for RTL simulation
- Cadence Genus (or Synopsys DC) + a 7 nm standard-cell PDK for synthesis

## Citation

SimCXL: Y. Wang et al., *"A CXL-Driven Coherent Heterogeneous Computing
Framework with Hardware-Calibrated Full-System Simulation,"* HPCA 2026.

## License

MIT. See [LICENSE](LICENSE).
