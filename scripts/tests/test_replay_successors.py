"""The facade successor selection of the testsuite replay: the checks and the replacement.

The reference is the testsuite's own FacadeSuccessors.load/select
(scripts/validate-facade-successors.rb). These tests build a small checkout.
"""
import json
from hashlib import sha256
import importlib.util
from pathlib import Path
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location(
    "replay_testsuite", Path(__file__).resolve().parents[1] / "replay-testsuite.py")
replay = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(replay)

# The payload as Psych writes it; the selection never parses it, it hashes it.
PAYLOAD_YAML = """schema: plurimath-corpus/converters/1
targets:
- asciimath
- omml
cases:
- id: boxed
  input: x
  input_format: asciimath
  expected:
    asciimath: x
    omml: <old/>
- id: plain
  input: y
  input_format: asciimath
  expected:
    asciimath: y
    omml: <p/>
"""
PAYLOAD = {
    "schema": "plurimath-corpus/converters/1",
    "targets": ["asciimath", "omml"],
    "cases": [
        {"id": "boxed", "input": "x", "input_format": "asciimath",
         "expected": {"asciimath": "x", "omml": "<old/>"}},
        {"id": "plain", "input": "y", "input_format": "asciimath",
         "expected": {"asciimath": "y", "omml": "<p/>"}},
    ],
}


class ReplaySuccessors(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.corpus = Path(self.tmp.name)
        (self.corpus / "corpus" / "asciimath").mkdir(parents=True)
        (self.corpus / "contracts" / "facade").mkdir(parents=True)
        self.payload = self.corpus / "corpus" / "asciimath" / "fences.yaml"
        self.payload.write_text(PAYLOAD_YAML, encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def profile(self, name, cases, **extra):
        document = {"schema": "plurimath-facade/successors/1", "profile": name,
                    "producer": {}, "cases": cases}
        document.update(extra)
        (self.corpus / "contracts" / "facade" / f"{name}.json").write_text(
            json.dumps(document), encoding="utf-8")
        return name

    def source(self, case_id="boxed"):
        return {"path": "corpus/asciimath/fences.yaml", "id": case_id,
                "sha256": sha256(self.payload.read_bytes()).hexdigest()}

    def test_a_successor_replaces_only_its_named_target_under_a_new_id(self):
        self.profile("writer-box-v1", [{"id": "boxed-writer-box-v1", "source": self.source(),
                                        "expected": {"omml": "<new/>", "asciimath": "x!"}}])
        by_path = replay.load_profiles(self.corpus, ["writer-box-v1"])
        raw = self.payload.read_bytes()
        selected = replay.successors_for(raw, PAYLOAD["cases"], by_path["corpus/asciimath/fences.yaml"])
        boxed = replay.apply_successor(PAYLOAD["cases"][0], selected["boxed"])
        self.assertEqual(boxed["id"], "boxed-writer-box-v1")
        self.assertEqual(boxed["expected"], {"asciimath": "x!", "omml": "<new/>"})
        self.assertEqual(PAYLOAD["cases"][0]["id"], "boxed")
        self.assertEqual(PAYLOAD["cases"][0]["expected"]["omml"], "<old/>")

    def test_an_object_expectation_keeps_its_object_form(self):
        entry = {"id": "boxed-writer-box-v1", "source": self.source(),
                 "expected": {"omml": {"output": "<new/>"}}}
        frozen = {"id": "boxed", "expected": {"asciimath": "x", "omml": {"output": "<old/>"}}}
        self.assertEqual(replay.apply_successor(frozen, entry)["expected"]["omml"], {"output": "<new/>"})
        with self.assertRaisesRegex(replay.SuccessorError, "representation"):
            replay.apply_successor(frozen, {"id": "boxed-writer-box-v1", "source": self.source(),
                                            "expected": {"omml": "<a string>"}})

    def test_an_output_may_become_a_refusal_but_not_the_reverse(self):
        refusal = {"error": {"category": "parse_error",
                             "error_class": "Plurimath::Math::ParseError", "message": "unsupported"}}
        entry = {"id": "boxed-writer-box-v1", "source": self.source(), "expected": {"omml": refusal}}
        self.assertEqual(replay.apply_successor(PAYLOAD["cases"][0], entry)["expected"]["omml"], refusal)
        frozen = {"id": "boxed", "expected": {"asciimath": "x", "omml": refusal}}
        with self.assertRaisesRegex(replay.SuccessorError, "representation"):
            replay.apply_successor(frozen, {"id": "boxed-writer-box-v1", "source": self.source(),
                                            "expected": {"omml": "back to output"}})

    def test_a_successor_that_changes_nothing_is_refused(self):
        entry = {"id": "boxed-writer-box-v1", "source": self.source(), "expected": {"asciimath": "x"}}
        with self.assertRaisesRegex(replay.SuccessorError, "must change"):
            replay.apply_successor(PAYLOAD["cases"][0], entry)

    def test_the_payload_must_hash_to_what_the_successor_recorded(self):
        entry = {"id": "boxed-writer-box-v1", "source": self.source(), "expected": {"omml": "<new/>"}}
        self.payload.write_text(PAYLOAD_YAML + "# edited\n", encoding="utf-8")
        with self.assertRaisesRegex(replay.SuccessorError, "checksum"):
            replay.successors_for(self.payload.read_bytes(), PAYLOAD["cases"], [entry])

    def test_the_frozen_row_must_exist_exactly_once(self):
        entry = {"id": "boxed-writer-box-v1", "source": self.source(), "expected": {"omml": "<new/>"}}
        raw = self.payload.read_bytes()
        with self.assertRaisesRegex(replay.SuccessorError, "exactly one"):
            replay.successors_for(raw, PAYLOAD["cases"] + [PAYLOAD["cases"][0]], [entry])
        with self.assertRaisesRegex(replay.SuccessorError, "exactly one"):
            replay.successors_for(raw, PAYLOAD["cases"][1:], [entry])

    def test_profile_names_and_ids_are_checked(self):
        with self.assertRaisesRegex(replay.SuccessorError, "invalid facade profile"):
            replay.load_profiles(self.corpus, ["Writer"])
        with self.assertRaisesRegex(replay.SuccessorError, "invalid facade profile"):
            replay.load_profiles(self.corpus, ["writer-box"])
        self.profile("writer-box-v1", [{"id": "renamed", "source": self.source(), "expected": {"omml": "x"}}])
        with self.assertRaisesRegex(replay.SuccessorError, "must name its source and profile"):
            replay.load_profiles(self.corpus, ["writer-box-v1"])
        case = {"id": "boxed-writer-box-v1", "source": self.source(), "expected": {"omml": "x"}}
        self.profile("writer-box-v1", [case, case])
        with self.assertRaisesRegex(replay.SuccessorError, "duplicate"):
            replay.load_profiles(self.corpus, ["writer-box-v1"])
        self.profile("writer-box-v1", [case], profile="writer-other-v1")
        with self.assertRaisesRegex(replay.SuccessorError, "differs from filename"):
            replay.load_profiles(self.corpus, ["writer-box-v1"])

    def test_no_profile_is_selected_implicitly(self):
        self.profile("writer-box-v1", [{"id": "boxed-writer-box-v1", "source": self.source(),
                                        "expected": {"omml": "<new/>"}}])
        self.assertEqual(replay.load_profiles(self.corpus, []), {})

    def test_a_reader_successor_carries_its_model_and_must_change_it(self):
        frozen = {**PAYLOAD["cases"][0],
                  "model": {"class": "Math::Symbols::Symbol", "fields": {"value": "\\{"}}}
        tree = {"class": "Math::Symbols::Paren::Lcurly", "fields": {}}
        entry = {"id": "boxed-reader-brace-v2", "source": self.source(), "model": tree,
                 "expected": {"omml": "<new/>"}}
        raw = self.payload.read_bytes()
        selected = replay.successors_for(raw, [frozen, PAYLOAD["cases"][1]], [entry])
        succeeded = replay.apply_successor(frozen, selected["boxed"])
        self.assertEqual((succeeded["id"], succeeded["model"]), ("boxed-reader-brace-v2", tree))
        self.assertEqual(frozen["model"]["class"], "Math::Symbols::Symbol")
        with self.assertRaisesRegex(replay.SuccessorError, "must change the model"):
            replay.successors_for(raw, [frozen, PAYLOAD["cases"][1]], [{**entry, "model": frozen["model"]}])

    def test_a_model_successor_must_be_an_output_successor(self):
        self.profile("reader-brace-v2", [{"id": "boxed-reader-brace-v2", "source": self.source(),
                                          "model": {"class": "Math::Symbols::Paren::Lcurly"}}])
        with self.assertRaisesRegex(replay.SuccessorError, "a model successor must be an output successor"):
            replay.load_profiles(self.corpus, ["reader-brace-v2"])


if __name__ == "__main__":
    unittest.main()
