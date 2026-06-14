"""Smoke test for the CEFE / PPU-APEX RTL.

Compiles the APEX admission pipeline with Icarus Verilog and runs the
testbench, asserting the paper's 9-cycle admit / 4-cycle reject latency and a
clean 5/5 pass. The top-K module implements the dual-zone exact O(1)-depth
design (7-entry EZ min-heap + 18-entry SZ flat array, three-branch admission).
Skipped when iverilog is not installed.
"""
import shutil
import subprocess
from pathlib import Path

import pytest

RTL_DIR = Path(__file__).resolve().parent.parent / "rtl"
RTL_CORE = [
    "ICG.sv", "APEX_EXPERT_BANK.sv", "APEX_PCM.sv", "APEX_MAC_ARRAY.sv",
    "APEX_TOPK_HEAP.sv", "APEX_WEIGHT_UPDATE.sv", "APEX_PIPELINE_CTRL.sv",
    "APEX_PIPELINE.sv", "APEX_PIPELINE_TB.sv",
]

pytestmark = pytest.mark.skipif(
    shutil.which("iverilog") is None or shutil.which("vvp") is None,
    reason="Icarus Verilog (iverilog/vvp) not installed",
)


@pytest.fixture(scope="module")
def sim_output(tmp_path_factory):
    out = tmp_path_factory.mktemp("apex_rtl")
    binary = out / "apex_sim"
    compile_cmd = ["iverilog", "-g2012", "-o", str(binary)] + [
        str(RTL_DIR / f) for f in RTL_CORE
    ]
    # iverilog emits "sorry:" notices for unsupported (but harmless) constructs;
    # it still produces a working binary and returns 0.
    res = subprocess.run(compile_cmd, capture_output=True, text=True)
    assert res.returncode == 0, f"iverilog compile failed:\n{res.stderr}"
    assert binary.exists(), "iverilog produced no simulation binary"
    run = subprocess.run(["vvp", str(binary)], capture_output=True, text=True,
                         cwd=str(out))
    return run.stdout + run.stderr


def test_all_testbench_checks_pass(sim_output):
    assert "ALL TESTS PASSED" in sim_output, sim_output
    assert "0 FAIL" in sim_output, sim_output


def test_admit_path_is_nine_cycles(sim_output):
    assert "Admitted in 9 cycles" in sim_output, sim_output


def test_reject_path_is_four_cycles(sim_output):
    assert "Rejected in 4 cycles" in sim_output, sim_output


def test_residency_reject_is_four_cycles(sim_output):
    assert "Residency reject in 4 cycles" in sim_output, sim_output
