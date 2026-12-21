"""The gateway reads the same author as the Julia client from the frozen stored bytes of every format
version (``test/data/frozen_records.toml``, ADR-0006). A red test here is a chain break: never edit the file."""

import tomllib
from pathlib import Path

import pytest

import handler as gw

FROZEN_RECORDS = tomllib.loads(
    (Path(__file__).parents[2] / "test/data/frozen_records.toml").read_text(encoding="utf-8"))["record"]


@pytest.mark.parametrize("frozen", FROZEN_RECORDS, ids=lambda frozen: frozen["name"])
def test_record_author_of_a_frozen_record(frozen):
    assert gw.record_author(bytes.fromhex(frozen["bytes"])) == frozen["client"]["user"]
