"""Replay the pinned plurimath-testsuite corpus through the installed package.

The corpus is the one the Ruby gem replays (its submodules/plurimath-testsuite
commit). Each conversion row is checked per target, byte for byte, against the
Ruby producer's output; each rejection row must be refused. Rows that do not
match yet are listed by id, with a reason, in tests/testsuite-expected-fail.json.
The run fails on any unlisted mismatch and on any listed row that now matches,
so the list can only shrink.

The facade successor profiles the pin names are selected the way the Ruby
gem's specs select them (plurimath-testsuite docs/facade-successors.adoc): a
successor replaces only the named target expectation of one frozen corpus row,
under a new ID, and is reported under that ID. The frozen payloads are never
changed, and a profile is never selected implicitly.

Usage:
  python scripts/replay-testsuite.py CORPUS_CHECKOUT [--pin FILE]
      [--expected-fail FILE] [--report FILE] [--write-expected-fail REASON]
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re
import subprocess
import sys

HERE = Path(__file__).resolve().parent.parent
PROFILE_NAME = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*-v[1-9][0-9]*\Z")


def corpus_loader():
    """A SafeLoader that resolves floats the way Ruby's Psych does.

    PyYAML follows YAML 1.1 and reads `1.123_456_789` as a float. Psych, which
    wrote and reads the corpus, allows no underscore after the point, so that
    scalar is the string a writer produced. Built on first use: the successor
    selection above is importable where PyYAML is not installed.
    """
    import yaml  # noqa: E402

    if "loader" not in corpus_loader.__dict__:
        class Loader(yaml.SafeLoader):
            pass

        Loader.yaml_implicit_resolvers = {
            key: [(tag, regexp) for tag, regexp in resolvers if tag != "tag:yaml.org,2002:float"]
            for key, resolvers in yaml.SafeLoader.yaml_implicit_resolvers.items()
        }
        Loader.add_implicit_resolver(
            "tag:yaml.org,2002:float",
            re.compile(r"^(?:[-+]?(?:[0-9][0-9_]*)?\.[0-9]*(?:[eE][-+][0-9]+)?"
                       r"|[-+]?\.(?:inf|Inf|INF)|\.(?:nan|NaN|NAN))$"),
            list("-+0123456789."))
        corpus_loader.loader = Loader
    return corpus_loader.loader
TARGETS = ("asciimath", "latex", "mathml", "unicodemath", "omml", "html")


def git_head(checkout):
    try:
        return subprocess.run(["git", "-C", str(checkout), "rev-parse", "HEAD"],
                              check=True, capture_output=True, text=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return None


def check_pin(checkout, pin):
    """The checkout must be the pinned commit, with the pinned provenance bytes."""
    head = git_head(checkout)
    if head is not None and head != pin["commit"]:
        sys.exit(f"testsuite checkout is {head}, pin is {pin['commit']}")
    digest = sha256((checkout / "corpus" / "provenance.yaml").read_bytes()).hexdigest()
    if digest != pin["provenance_sha256"]:
        sys.exit(f"corpus/provenance.yaml sha256 {digest} does not match the pin")


class SuccessorError(Exception):
    """A facade successor profile the testsuite's own loader would refuse."""


def load_profiles(corpus, names):
    """The corpus successors of the named facade profiles, by payload path.

    The checks are those of the testsuite's FacadeSuccessors.load that a corpus
    replay can make: the profile names its file, IDs and sources are unique,
    and a successor ID is its source ID and the profile. The source checksum
    and the frozen row are checked when the payload is read.
    """
    by_path = {}
    for name in names:
        if not PROFILE_NAME.fullmatch(name):
            raise SuccessorError(f"invalid facade profile {name}")
        data = json.loads((corpus / "contracts" / "facade" / f"{name}.json").read_bytes())
        if data["schema"] != "plurimath-facade/successors/1" or data["profile"] != name:
            raise SuccessorError(f"facade profile differs from filename: {name}")
        cases = data["cases"]
        ids = [case["id"] for case in cases]
        sources = [(case["source"]["path"], case["source"]["id"]) for case in cases]
        if len(set(ids)) != len(ids) or len(set(sources)) != len(sources):
            raise SuccessorError("duplicate facade successor or source")
        for case in cases:
            source = case["source"]
            if case["id"] != f"{source['id']}-{name}":
                raise SuccessorError("successor ID must name its source and profile")
            # A reader change moves the model with the expectations it explains.
            if "model" in case and "expected" not in case:
                raise SuccessorError("a model successor must be an output successor")
            if "expected" in case:
                if not source["path"].startswith("corpus/"):
                    raise SuccessorError("output successor must reference a corpus row")
                by_path.setdefault(source["path"], []).append(case)
    return by_path


def successors_for(raw, cases, entries):
    """The successors of one payload, keyed by frozen row ID.

    The payload's bytes must hash to what each successor recorded, and the
    frozen row must exist exactly once — a changed source is an error, never a
    silent re-expectation. A model the successor carries must differ from the
    frozen row's.
    """
    found = {}
    for entry in entries:
        source = entry["source"]
        if sha256(raw).hexdigest() != source["sha256"]:
            raise SuccessorError(f"source checksum differs: {source['path']}")
        frozen = [case for case in cases if case["id"] == source["id"]]
        if len(frozen) != 1:
            raise SuccessorError("expected exactly one frozen source row")
        if "model" in entry and entry["model"] == frozen[0].get("model"):
            raise SuccessorError("successor must change the model")
        found[source["id"]] = entry
    return found


def apply_successor(case, entry):
    """One successor: a new ID, and only the named target expectations replaced.

    An output may become a refusal; a refusal never becomes an output, and a
    successor that does not change the expectation is an error. A reader's
    successor replaces the model too: the tree the writers now answer for.
    """
    expected = dict(case["expected"])
    for target, value in entry["expected"].items():
        previous = expected[target]
        to_refusal = isinstance(previous, str) and isinstance(value, dict) and "error" in value
        if isinstance(previous, str) != isinstance(value, str) and not to_refusal:
            raise SuccessorError("successor cannot change an outcome's representation")
        if previous == value:
            raise SuccessorError("successor must change the named expectation")
        expected[target] = value
    succeeded = {**case, "id": entry["id"], "expected": expected}
    if "model" in entry:
        succeeded["model"] = entry["model"]
    return succeeded


def write_options(call):
    if not call:
        return {}
    args = call["args"]
    if call["method"] == "number_formatter":
        return {"formatterOptions": {"profile": "standard", "locale": args.get("locale"),
                                     "options": args.get("options") or {},
                                     "precision": args.get("precision"),
                                     "stringFormat": args.get("string_format")}}
    if call["method"] == "unitsml":
        return {"unitsml": args}
    raise ValueError(f"unsupported call {call['method']}")


def outcome(fn):
    # The installed package is needed from here on; the successor selection
    # above it is importable without one.
    import plurimath  # noqa: E402  (the package is imported where it is used)
    from plurimath.facade import FacadeError  # noqa: E402

    try:
        return ("output", fn())
    except FacadeError as error:
        return ("refused", error.code, str(error))
    except Exception as error:  # a crash is a mismatch, recorded with its type
        return ("crash", f"{type(error).__name__}: {error}")


def replay(corpus, successors):
    """Yield (row_id, ok, detail) for every target of every case."""
    import plurimath  # noqa: E402
    import yaml  # noqa: E402

    loader = corpus_loader()
    for path in sorted((corpus / "corpus").glob("*/*.yaml")):
        raw = path.read_bytes()
        payload = yaml.load(raw, Loader=loader)
        rel = path.relative_to(corpus / "corpus").as_posix()
        rejection = payload["schema"] == "plurimath-corpus/rejections/1"
        targets = payload.get("targets", [])
        selected = successors_for(raw, payload["cases"], successors.get(f"corpus/{rel}", []))
        for frozen in payload["cases"]:
            entry = selected.get(frozen["id"])
            case = apply_successor(frozen, entry) if entry else frozen
            base = f"{rel}#{case['id']}"
            parsed = outcome(lambda: plurimath.parse(case["input"], case["input_format"]))
            if rejection:
                ok = parsed[0] == "refused"
                yield f"{base}@refusal", ok, None if ok else parsed
                continue
            options = write_options(case.get("call"))
            for target in targets:
                expected = case["expected"][target]
                if not isinstance(expected, dict):
                    expected = {"output": expected}
                if parsed[0] != "output":
                    yield f"{base}@{target}", False, parsed
                    continue
                got = outcome(lambda: parsed[1].write(target, **options))
                if "output" in expected:
                    ok = got == ("output", expected["output"])
                else:
                    ok = got[0] == "refused"
                yield f"{base}@{target}", ok, None if ok else got


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("corpus", type=Path)
    parser.add_argument("--pin", type=Path, default=HERE / "tests" / "testsuite-pin.json")
    parser.add_argument("--expected-fail", type=Path,
                        default=HERE / "tests" / "testsuite-expected-fail.json")
    parser.add_argument("--report", type=Path)
    parser.add_argument("--write-expected-fail", metavar="REASON",
                        help="rewrite the expected-fail list from this run (maintenance only)")
    args = parser.parse_args()

    pin = json.loads(args.pin.read_bytes())
    check_pin(args.corpus, pin)
    try:
        successors = load_profiles(args.corpus, pin.get("facade_profiles", []))
        rows = list(replay(args.corpus, successors))
    except SuccessorError as error:
        sys.exit(f"facade successor profile: {error}")
    failed = {row_id: detail for row_id, ok, detail in rows if not ok}

    if args.write_expected_fail:
        doc = json.loads(args.expected_fail.read_bytes()) if args.expected_fail.exists() else {}
        old = doc.get("rows", {})
        doc["testsuite_commit"] = pin["commit"]
        doc["rows"] = {row_id: old.get(row_id, args.write_expected_fail) for row_id in sorted(failed)}
        args.expected_fail.write_text(json.dumps(doc, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")

    listed = json.loads(args.expected_fail.read_bytes())
    if listed["testsuite_commit"] != pin["commit"]:
        sys.exit("expected-fail list was written for another testsuite commit")
    listed = listed["rows"]
    unexpected = sorted(set(failed) - set(listed))
    stale = sorted(set(listed) - set(failed))
    unknown = sorted(set(listed) - {row_id for row_id, _, _ in rows})

    summary = {"testsuite_commit": pin["commit"], "rows": len(rows),
               "passed": len(rows) - len(failed), "expected_fail": len(set(failed) & set(listed)),
               "unexpected_fail": unexpected, "now_passing": stale, "unknown_ids": unknown}
    if args.report:
        detail = {row_id: failed[row_id] for row_id in sorted(failed)}
        args.report.write_text(json.dumps({**summary, "failures": detail}, indent=1,
                                          ensure_ascii=False, default=str) + "\n", encoding="utf-8")
    print(json.dumps({k: (v if not isinstance(v, list) else v[:20]) for k, v in summary.items()},
                     ensure_ascii=False))
    for row_id in unexpected[:20]:
        print(f"UNEXPECTED {row_id}: {str(failed[row_id])[:300]}")
    for row_id in stale[:20]:
        print(f"NOW PASSING (remove from list) {row_id}")
    return 1 if unexpected or stale or unknown else 0


if __name__ == "__main__":
    sys.exit(main())
