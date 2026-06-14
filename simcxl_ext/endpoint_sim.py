"""Cycle-level CXL-endpoint descriptor-burst simulator.

This is the endpoint-pipeline model behind the multi-host admission-latency
numbers in the paper (Section 5.5 / the ``ia2`` experiment): it tracks the
descriptor ring, the scorer pipeline (fast-path admit vs reject / null
completion), DMA-initiation back-pressure, and per-descriptor queuing delay.

The per-descriptor admit / reject cycle counts (``fast_path_cycles`` = 8,
``reject_path_cycles`` = 3) are the SimCXL-model counts that the synthesizable
APEX RTL is cross-checked against (9 / 4 cycles including the shared MMIO
dequeue stage; see ../rtl). All other parameters are documented in
``docs/SIMCXL_EXTENSION.md``.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any, Dict, List

import numpy as np


@dataclass
class EndpointConfig:
    """CXL endpoint hardware configuration."""
    descriptor_ring_depth: int = 256
    completion_ring_depth: int = 256
    scorer_pipeline_stages: int = 4
    scorer_clock_mhz: float = 1500.0   # 1.5 GHz endpoint scorer clock
    fast_path_cycles: int = 8          # admit path (RTL: 9 incl. MMIO dequeue)
    reject_path_cycles: int = 3        # reject path (RTL: 4 incl. MMIO dequeue)
    null_completion_cycles: int = 2
    metadata_read_ns: float = 110.0
    dma_initiation_cycles: int = 4
    max_outstanding_dma: int = 16
    backpressure_threshold: float = 0.85  # ring occupancy that asserts backpressure


@dataclass
class DescriptorBurst:
    """A burst of descriptors submitted to the endpoint by one tenant."""
    n_descriptors: int
    inter_arrival_ns: float
    tenant_id: int
    priority: int = 0
    is_phase_shift: bool = False


@dataclass
class EndpointState:
    """Mutable state of the endpoint pipeline, carried across bursts."""
    cycle: int = 0
    desc_ring_occupancy: int = 0
    comp_ring_occupancy: int = 0
    outstanding_dma: int = 0
    backpressure_active: bool = False
    total_admitted: int = 0
    total_rejected: int = 0
    total_null_completions: int = 0
    total_backpressure_cycles: int = 0
    total_stall_cycles: int = 0
    latencies: List[float] = field(default_factory=list)
    per_tenant_admitted: Dict[int, int] = field(default_factory=dict)
    per_tenant_rejected: Dict[int, int] = field(default_factory=dict)
    fault_events: List[Dict[str, Any]] = field(default_factory=list)


def simulate_endpoint_burst(
    burst: DescriptorBurst,
    config: EndpointConfig,
    state: EndpointState,
    scorer_accept_rate: float = 0.6,
    rng: "np.random.Generator | None" = None,
) -> EndpointState:
    """Process one descriptor burst through the endpoint pipeline.

    Models the descriptor ring fill/drain, the scorer accept/reject decision,
    null completion for rejects, DMA initiation for admits, back-pressure when
    rings fill, and per-descriptor queuing delay. Returns the mutated state so
    successive bursts (e.g. one per host) accumulate contention.
    """
    if rng is None:
        rng = np.random.default_rng(42)

    cycle_ns = 1000.0 / config.scorer_clock_mhz
    inter_arrival_cycles = max(1, int(burst.inter_arrival_ns / cycle_ns))

    for desc_idx in range(burst.n_descriptors):
        # Ring drains at one descriptor per fast_path_cycles (pipeline rate).
        drain_per_arrival = inter_arrival_cycles / config.fast_path_cycles
        state.desc_ring_occupancy = max(
            0, state.desc_ring_occupancy - int(drain_per_arrival)
        )

        ring_util = state.desc_ring_occupancy / config.descriptor_ring_depth
        if ring_util >= config.backpressure_threshold:
            state.backpressure_active = True
            stall = int(config.fast_path_cycles * 3)
            state.total_stall_cycles += stall
            state.total_backpressure_cycles += stall
            state.cycle += stall
            state.desc_ring_occupancy = int(config.descriptor_ring_depth * 0.5)
        else:
            state.backpressure_active = False

        state.desc_ring_occupancy += 1

        accept = rng.random() < scorer_accept_rate
        if accept:
            latency_cycles = config.fast_path_cycles + config.dma_initiation_cycles
            state.total_admitted += 1
            state.per_tenant_admitted[burst.tenant_id] = (
                state.per_tenant_admitted.get(burst.tenant_id, 0) + 1
            )
            state.outstanding_dma += 1
            if state.outstanding_dma > config.max_outstanding_dma:
                dma_stall = config.fast_path_cycles * 2
                latency_cycles += dma_stall
                state.total_stall_cycles += dma_stall
                state.outstanding_dma = config.max_outstanding_dma
        else:
            latency_cycles = config.reject_path_cycles + config.null_completion_cycles
            state.total_rejected += 1
            state.per_tenant_rejected[burst.tenant_id] = (
                state.per_tenant_rejected.get(burst.tenant_id, 0) + 1
            )
            state.total_null_completions += 1

        # Queuing delay from ring depth (M/D/1 approximation).
        if state.desc_ring_occupancy > config.scorer_pipeline_stages:
            queue_wait = (state.desc_ring_occupancy - config.scorer_pipeline_stages) * 2
            latency_cycles += queue_wait

        state.comp_ring_occupancy += 1
        if state.comp_ring_occupancy >= config.completion_ring_depth:
            state.comp_ring_occupancy = config.completion_ring_depth // 2
            state.total_stall_cycles += 4

        state.latencies.append(latency_cycles * cycle_ns)
        state.cycle += inter_arrival_cycles

        # DMA completions drain asynchronously.
        if state.outstanding_dma > 0 and desc_idx % 4 == 0:
            state.outstanding_dma -= 1

    return state
