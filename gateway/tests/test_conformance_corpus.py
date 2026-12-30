"""The gateway accepts the frozen bytes of every case of the conformance corpus (``test/data/cbor_conformance``).
Its check 3 needs ``cbor2``'s canonical encoder to give the Julia encoder's bytes (ADR-0035), so a red test here
after a ``cbor2`` upgrade means the gateway would refuse valid records."""

import json
from pathlib import Path

import pytest

import handler as gw

CORPUS = Path(__file__).parents[2] / "test/data/cbor_conformance"
FROZEN_HEX = [line.split() for line in (CORPUS / "frozen_hex.txt").read_text(encoding="utf-8").splitlines()]


def test_every_case_of_the_corpus_has_frozen_bytes():
    cases = json.loads((CORPUS / "corpus.json").read_text(encoding="utf-8"))
    assert len(cases) == 96
    assert [name for name, _ in FROZEN_HEX] == [case["name"] for case in cases]


@pytest.mark.parametrize("frozen", [pytest.param(hex, id=name) for name, hex in FROZEN_HEX])
def test_frozen_bytes_are_accepted(frozen):
    gw.decode_record(bytes.fromhex(frozen))
