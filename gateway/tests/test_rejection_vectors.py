"""The gateway refuses the stored bytes that the Julia client refuses (ADR-0035): both suites read
``test/data/rejection_vectors.toml``. An entry marked ``julia_only`` breaks a rule of the envelope, which the
gateway does not check."""

import tomllib
from pathlib import Path

import pytest

import handler as gw

VECTORS = tomllib.loads(
    (Path(__file__).parents[2] / "test/data/rejection_vectors.toml").read_text(encoding="utf-8"))
SHARED = [v for v in VECTORS["refused"] if not v["julia_only"]]


@pytest.mark.parametrize("vector", VECTORS["accepted"], ids=lambda v: v["name"])
def test_control_record_is_accepted(vector):
    assert gw.record_author(bytes.fromhex(vector["bytes"])) == "alice"


@pytest.mark.parametrize("vector", SHARED, ids=lambda v: v["name"])
def test_rejection_vector_is_refused(vector):
    with pytest.raises(gw.Refusal) as refusal:
        gw.record_author(bytes.fromhex(vector["bytes"]))
    assert (refusal.value.status, refusal.value.code) == (400, "not_cbor_map")
