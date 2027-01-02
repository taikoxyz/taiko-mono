"""An empty trigger or an endpoint that already holds must not count as progress coverage."""

from pathlib import Path
import runpy
from tempfile import TemporaryDirectory
import unittest
import xml.etree.ElementTree as ET

from check import HERE


probe = runpy.run_path(str(HERE.parent / "check_progress.py"))


class ProgressTest(unittest.TestCase):
    def test_each_height_needs_a_pending_example_in_at_least_one_graph(self):
        first = """
"Case Model.tla:7@41"
"Case Model.tla:7@42"
"Met Model.tla:7@41"
"Met Model.tla:7@42"
"""
        second = """
"Case Model.tla:7@42"
"Case Model.tla:7@43"
"Due Model.tla:7@42"
"Due Model.tla:7@42"
"""
        pending, met, absent = probe["classify"](
            {"Model.tla:7"}, {"First": first, "Second": second}
        )
        self.assertEqual(pending, {"Model.tla:7@42": {"Second"}})
        self.assertEqual(met, {"Model.tla:7@41"})
        self.assertEqual(absent, {"Model.tla:7@43"})

    def test_missing_domain_or_marker_from_another_graph_fails(self):
        site = {"Model.tla:7"}
        with self.assertRaises(ValueError):
            probe["classify"](site, {"First": ""})
        with self.assertRaises(ValueError):
            probe["classify"](site, {"First": '"Case Model.tla:7"', "Second": '"Due Model.tla:7"'})

    def test_keep_the_invariants_and_remove_all_temporal_properties(self):
        with TemporaryDirectory() as directory:
            path = Path(directory, "JoinRefresh.cfg")
            state = 'CONSTANT Scenario = "JoinRefresh"\nSPECIFICATION Spec\nINVARIANT Safety\n'
            original = state + "PROPERTY Order\nPROPERTY Progress\nPROPERTY ResumeProgress\n"
            path.write_text(original)
            self.assertEqual(probe["state_config"](path), state)
            path.write_text(original + "PROPERTIES Another\n")
            with self.assertRaises(ValueError):
                probe["state_config"](path)

    def test_resume_example_tracks_the_property_in_the_model(self):
        def node(op, *children):
            expr = ET.Element("OpApplNode")
            ref = ET.SubElement(ET.SubElement(expr, "operator"), "Ref")
            ET.SubElement(ref, "UID").text = op
            ET.SubElement(expr, "operands").extend(children)
            return expr

        names = {op: op for op in ("=>", "ResumeInputs", "<>", "[]", "AtLatest", "\\land")}
        latest = node("AtLatest")
        stable = node("<>", node("[]", latest))
        inputs = node("ResumeInputs")
        probe["check_resume"](node("=>", inputs, stable), names)
        with self.assertRaises(ValueError):
            probe["check_resume"](node("=>", node("\\land", inputs, latest), stable), names)
        with self.assertRaises(ValueError):
            probe["check_resume"](node("=>", inputs, latest), names)

    def test_resume_requires_a_temporal_counterexample_to_the_single_negative_property(self):
        result = "Error: Temporal properties were violated.\nError: The following behavior constitutes a counter-example:\n"
        self.assertTrue(probe["resume_example"](13, result))
        self.assertFalse(probe["resume_example"](0, result))
        self.assertFalse(probe["resume_example"](13, "Error: Temporal properties were violated.\n"))
        self.assertFalse(probe["resume_example"](12, "Error: Invariant Safety is violated.\n"))
