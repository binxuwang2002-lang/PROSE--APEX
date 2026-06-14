"""Smoke tests for the SimCXL-extension ordering guarantee.

These assert the headline invariant the paper rests on: CEFE holds zero RPE
while fetch-then-score does not, at every chunk granularity.
"""
import importlib

import pytest


def _admission_sim():
    return importlib.import_module("simcxl_ext.cxl_admission_sim")


def test_cefe_holds_zero_rpe_at_all_granularities():
    sim = _admission_sim()
    for chunk_kib in (4, 16, 64, 256):
        n = max(64, (64 * 1024 // (chunk_kib * 1024)) * 256)
        cfg = sim.SimConfig(n_candidates=n, budget_per_step=64,
                            top_k_useful=32, useful_fraction=0.04)
        r = sim.run_closed_loop("cefe", "odus_x", cfg, n_steps=64, seed=0)
        assert r["rpe_bytes_mean"] == 0.0, (
            f"CEFE must hold zero RPE at {chunk_kib} KiB, got {r['rpe_bytes_mean']}")


def test_fetch_then_score_incurs_rpe():
    sim = _admission_sim()
    cfg = sim.SimConfig(n_candidates=1024, budget_per_step=64,
                        top_k_useful=32, useful_fraction=0.04)
    r = sim.run_closed_loop("fts_quest", "quest", cfg, n_steps=64, seed=0)
    assert r["rpe_bytes_mean"] > 0.0, "fetch-then-score must expose rejected payload"


def test_cefe_useful_efficiency_beats_fts():
    sim = _admission_sim()
    cfg = sim.SimConfig(n_candidates=1024, budget_per_step=64,
                        top_k_useful=32, useful_fraction=0.04)
    cefe = sim.run_closed_loop("cefe", "odus_x", cfg, n_steps=64, seed=0)
    fts = sim.run_closed_loop("fts_quest", "quest", cfg, n_steps=64, seed=0)
    assert cefe["useful_frac_of_fetched"] >= fts["useful_frac_of_fetched"]


def test_package_exposes_simcxl_timing():
    ext = importlib.import_module("simcxl_ext")
    t = ext.SimCXLTiming()
    # Inherited, calibrated SimCXL constants must be present and sane.
    assert t.proto_proc_lat_ns > 0
    assert t.cxl_link_bw_gbps > 0
    assert t.req_queue_depth > 0
