"""The live proof comparison must see every request, outcome and pressure sample."""

import io
import json
import unittest
from unittest.mock import patch
from pathlib import Path
from tempfile import TemporaryDirectory

import proof_service
from proof_service import DRIVEN, NATIVE, Row, actions, index, stage_network


def sample(transient, early):
    data = [(1, 0, 0)]
    if transient:
        data.extend(((2, 0, 2), (3, 0, 2)))
    data.extend(((2, 0, 2), (4, 0, 2)))
    if not early:
        data.extend(((2, 0, 1), (4, 0, 1), (5, 0, 0)))
    data.extend(((6, 0, 2), (7, 0, 0), (8, 0, 0)))
    if not early:
        data.append((9, 0, 0))
    data.extend(((2, 2, 4), (4, 2, 4)))
    return tuple(Row(transient, early, event, p, h, 0, 0, 0, 0, 0, 0, 0)
                 for event, p, h in data)


class ProofServiceTest(unittest.TestCase):
    def test_worker_build_uses_one_locked_archive(self):
        with TemporaryDirectory() as tmp, patch("proof_service.run") as run:
            work = Path(tmp)
            binary = work / "raiko2"
            binary.touch()
            event = json.dumps({"executable": str(binary), "target": {"name": binary.name}})
            run.side_effect = [proof_service.HOST, "", "", event]
            self.assertEqual(proof_service.build_host(work, work), str(binary.resolve()))
            revision, archive, _, cargo = run.call_args_list
            self.assertEqual(revision.args[0][-1], proof_service.HOST + "^{commit}")
            self.assertEqual(archive.args[0][-1], proof_service.HOST)
            self.assertEqual(cargo.args[1], work / "host")
            for flag in ("--offline", "--locked", "raiko2/etna-host"):
                self.assertIn(flag, cargo.args[0])

    def test_worker_build_rejects_missing_or_duplicate_binaries(self):
        with TemporaryDirectory() as tmp, patch("proof_service.run") as run:
            binary = Path(tmp) / "raiko2"
            binary.touch()
            event = json.dumps({"executable": str(binary), "target": {"name": binary.name}})
            for error, output in (("Missing", event), ("Duplicate", event + "\n" + event)):
                work = Path(tmp) / error
                work.mkdir()
                run.side_effect = [proof_service.HOST, "", "", output]
                with self.assertRaisesRegex(SystemExit, error):
                    proof_service.build_binaries(work, work, ("raiko2", "raiko2-sgx-service"))

    def test_only_the_selected_host_revision_can_supply_binaries(self):
        original, *alternates = proof_service.HOST_REVISIONS
        self.assertIn("141167551bf9b35a76f2afef421a6f86ba464bc0", alternates)
        with TemporaryDirectory() as directory, patch("proof_service.run") as run:
            root = Path(directory)
            with self.assertRaises(SystemExit):
                proof_service.build_binaries(root, root, ("raiko2",), "main")
            run.assert_not_called()
            run.return_value = original
            for alternate in alternates:
                with self.subTest(revision=alternate), self.assertRaises(SystemExit):
                    proof_service.build_binaries(root, root, ("raiko2",), alternate)
            self.assertEqual(run.call_count, len(alternates))
            self.assertFalse((root / "host").exists())

    def test_both_drivers_keep_the_client_and_worker_pins_separate(self):
        import proof_success
        choices = [([], proof_service.HOST)]
        choices.extend((["--raiko2-revision", pin], pin) for pin in proof_service.HOST_REVISIONS)
        with TemporaryDirectory() as directory:
            jar = Path(directory, "tools.jar")
            jar.touch()
            args = ["compare", str(jar), "--raiko2-repo", directory, "--revision", "client"]
            for driver in (proof_service, proof_success):
                for extra, revision in choices:
                    with (
                        self.subTest(driver=driver.__name__, revision=revision),
                        patch("sys.argv", args + extra),
                        patch("sys.stdout", new_callable=io.StringIO) as output,
                        patch("proof_service.run", return_value="client-pin") as resolve,
                        patch("proof_service.build_binaries", return_value={"raiko2": jar}) as build,
                        patch("proof_service.verify") as compare,
                    ):
                        if driver is proof_service:
                            driver.main()
                        else:
                            driver.main(compare)
                        self.assertIn("client^{commit}", resolve.call_args.args[0])
                        self.assertEqual(build.call_args.args[-1], revision)
                        self.assertEqual(compare.call_args.args[2], "client-pin")
                        self.assertIn(revision, output.getvalue())
            with (
                patch("sys.argv", args + ["--raiko2-revision", "main"]),
                patch("sys.stderr", new_callable=io.StringIO),
                patch("proof_service.run") as run,
            ):
                with self.assertRaises(SystemExit):
                    proof_service.main()
                run.assert_not_called()

    def test_drivers_only_take_worker_and_rival_choices(self):
        model = index([sample(*key) for key in DRIVEN], DRIVEN)
        self.assertEqual(actions(model), sorted(DRIVEN))
        self.assertEqual(set(DRIVEN) | set(NATIVE), {(0, 1), (0, 0), (1, 0), (1, 1)})
        self.assertFalse(set(DRIVEN) & set(NATIVE))

    def test_missing_or_duplicate_execution(self):
        logs = [sample(*key) for key in NATIVE]
        for batch in ([], logs[:1], logs + logs[:1], [(), *logs]):
            with self.assertRaises(SystemExit):
                index(batch, NATIVE)

    def test_dropped_attempt_or_mixed_input(self):
        key = (1, 0)
        rows = sample(*key)
        for log in (rows[:1]+rows[3:], rows[:-1], rows[:-1]+(rows[-1]._replace(early=1),)):
            with self.assertRaises(SystemExit):
                index([log], {key})

    def test_exhaustion_needs_external_restart_after_rival_progress(self):
        rows = sample(0, 0)
        index([rows], {(0, 0)})
        for log in (rows[:-3] + rows[-2:], rows[:-3] + (rows[-3]._replace(event=8),)
                    + rows[-2:], (rows[-3],) + rows[:-3] + rows[-2:]):
            with self.assertRaises(SystemExit):
                index([log], {(0, 0)})

    def test_require_recognized_disposable_anvil_config(self):
        with TemporaryDirectory() as tmp:
            src = Path(tmp) / "crates/test-harness/src"
            src.mkdir(parents=True)
            file = src / "anvil.rs"
            file.write_text('let configured = "31337";')
            with self.assertRaises(SystemExit):
                stage_network(Path(tmp))
            self.assertEqual(file.read_text(), 'let configured = "31337";')
