"""Keep status names consistent across the result writer and its readers."""

import json
import re
from pathlib import Path

from testgrid.collect import STATUS_RANK

ENGINE = Path(__file__).resolve().parents[2]


def test_result_status_vocabulary() -> None:
    writer = (ENGINE / "scripts/lib/result-emit.sh").read_text(encoding="utf-8")
    (marker,) = re.findall(r"^# STATUS-VOCAB: (.+)$", writer, re.MULTILINE)
    statuses = set(marker.split())
    assert statuses == STATUS_RANK.keys()

    # Check the executable case arm as well as its comment.
    (accepted,) = re.findall(r"^\s*([A-Z_|]+)\) return 0 ;;", writer, re.MULTILINE)
    assert set(accepted.split("|")) == statuses
    schema = json.loads((ENGINE / "templates/result.schema.json").read_text(encoding="utf-8"))
    assert set(schema["$defs"]["status"]["enum"]) == statuses


def test_dispatch_statuses_belong_to_vocabulary() -> None:
    dispatch = (ENGINE / "scripts/dispatch-swarm.sh").read_text(encoding="utf-8")
    (classification,) = re.findall(r'case "\$_scen_status" in(.*?)esac', dispatch, re.DOTALL)
    arms = re.findall(r"^\s*([\w|-]+)\)", classification, re.MULTILINE)
    assert arms
    named = {status for arm in arms for status in arm.split("|")}
    # Cloud AUTHORED is assigned before execution, outside the classification case.
    named.update(re.findall(r'^\s*_scen_status="([A-Z_]+)"', dispatch, re.MULTILINE))
    assert named <= STATUS_RANK.keys()
