"""The locale-symbol authority through the installed facade (plurimath#649).

Plurimath MUST USE RHOELLA: the gem's ``SymbolResolver`` reads each locale's
number symbols from rhoella first and the table as the fallback, and the
native engine keeps that law. ``initialize_facade`` attaches the installed
``rhoella-cldr`` package's data once per process; without the package, the
engine's generated CLDR table answers.

The installed legs run offline without the package and prove the fallback;
the testsuite replay job installs the package and runs this module beside the
whole corpus, through the rhoella path.
"""
import importlib.util
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

import plurimath.facade as facade


class RecordingKernel:
    def __init__(self):
        self.requests = []

    def request(self, value):
        self.requests.append(value)
        return {"abi_version": 1, "ok": True, **value}


def data_package(directory):
    """A ``rhoella_cldr`` module standing in for the package, with ``PATH``."""
    module = types.ModuleType("rhoella_cldr")
    module.PATH = str(directory)
    return module


class CldrDataPath(unittest.TestCase):
    def setUp(self):
        facade._cldr_data_attached = False
        self.kernel = RecordingKernel()

    def tearDown(self):
        facade._cldr_data_attached = False

    def test_attaches_the_installed_data_once_per_process(self):
        installed = importlib.util.find_spec("rhoella_cldr") is not None
        self.assertEqual(facade._attach_cldr_data(self.kernel), installed)
        if not installed:
            self.assertEqual(self.kernel.requests, [])
            return
        import rhoella_cldr

        self.assertEqual(
            self.kernel.requests, [{"op": "cldr_data_dir", "path": rhoella_cldr.PATH}]
        )
        # Once per process: a later kernel sends nothing.
        self.assertTrue(facade._attach_cldr_data(RecordingKernel()))
        self.assertEqual(len(self.kernel.requests), 1)

    def test_without_the_package_the_generated_table_answers(self):
        with patch.dict(sys.modules, {"rhoella_cldr": None}):
            self.assertFalse(facade._attach_cldr_data(self.kernel))
        self.assertEqual(self.kernel.requests, [])

    def test_a_source_checkout_without_laid_down_data_attaches_nothing(self):
        package = data_package("/nonexistent/rhoella-cldr/data")
        with patch.dict(sys.modules, {"rhoella_cldr": package}):
            self.assertFalse(facade._attach_cldr_data(self.kernel))
        self.assertEqual(self.kernel.requests, [])
        self.assertFalse(facade._cldr_data_attached)

    def test_a_facade_that_refuses_the_operation_raises(self):
        class RefusingKernel:
            def request(self, value):
                raise facade.FacadeError(
                    {"code": "unported_capability", "message": "unported promised facade operation"}
                )

        with tempfile.TemporaryDirectory() as directory:
            package = data_package(Path(directory) / "data")
            Path(package.PATH).mkdir()
            with patch.dict(sys.modules, {"rhoella_cldr": package}):
                with self.assertRaises(facade.FacadeError):
                    facade._attach_cldr_data(RefusingKernel())
        self.assertFalse(facade._cldr_data_attached)

    def test_the_installed_facade_renders_through_whichever_path_is_attached(self):
        try:
            kernel = facade.initialize_facade()
        except facade.FacadeUnavailableError as error:
            self.skipTest(f"no bundled native facade: {error}")
        formula = kernel.parse("1234567.891", "asciimath")
        self.assertEqual(
            formula.write("asciimath", formatter_options={"profile": "base", "locale": "de"}),
            "1.234.567,891",
        )
        self.assertEqual(
            formula.write("asciimath", formatter_options={"profile": "base", "locale": "hi"}),
            "12,34,567.891",
        )


if __name__ == "__main__":
    unittest.main()
