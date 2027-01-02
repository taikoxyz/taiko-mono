"""Pin the lander replay boundary and require a full payload after overlap."""

import json
import unittest
from tempfile import TemporaryDirectory
from pathlib import Path

import publication


class PublicationTests(unittest.TestCase):
    first = publication.Row(5, 1, 15, 0, 0, 3, 100, 100, 10, 1, 1, 100, 110, 10, 20, 2, 9, 15, 2, 6, 100, 20, 20, 21)
    retry = publication.Row(5, 2, 15, 105, 0, 0, 105, 105, 0, 0, 1, 100, 110, 10, 20, 2, 9, 15, 0, 3, 110, 22, 20, 23)

    def test_only_environment_inputs_cross_to_the_lander(self):
        rows = (self.first, self.retry)
        modified = tuple(row._replace(**{k: 99 for k in row._fields[6:]}) for row in rows)
        actions = publication.actions({(5, 1, 2): rows})
        self.assertEqual(actions, [[(5, 1, 15, 0, 0, 3), (5, 2, 15, 105, 0, 0)]])
        self.assertEqual(actions, publication.actions({(5, 1, 2): modified}))

    def test_uses_one_staged_test_and_requires_worktree_identity(self):
        workspace = Path("sample").resolve()
        marker = f"ETNA-WORKSPACE {workspace}"
        success = "test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured"
        payload = f"ETNA {json.dumps([self.first, self.retry])}"
        output = "\n".join([marker, payload, success])
        self.assertEqual(publication.parse(output, workspace), [(self.first, self.retry)])
        for bad in (output.replace(marker, ""), output.replace(marker, marker + "-old"),
                    marker + "\n" + output, output.replace(success, ""), output.replace("1 passed", "0 passed"),
                    output.replace("105", "true"), output.replace(payload, "ETNA [[1, 2]]")):
            with self.subTest(output=bad), self.assertRaises(SystemExit):
                publication.parse(bad, workspace)

    def test_retry_controls_include_a_plausible_but_truncated_job(self):
        logs = {(5, 1, 2): (self.first, self.retry)}
        bad = set(publication.controls(logs))
        suffix = self.retry._replace(p=105, blocks=5, txs=10, blobs=1, cuts=4)
        self.assertIn((self.first, suffix), bad)
        self.assertIn((self.first, self.retry._replace(proofs=1)), bad)
        self.assertIn((self.first, self.retry._replace(reads=10)), bad)
        self.assertIn((self.first, self.retry._replace(job_l1=21)), bad)
        self.assertNotIn((self.first, self.retry), bad)

    def test_provider_fixtures_follow_known_interfaces_without_changing_client_sources(self):
        with TemporaryDirectory() as tmp:
            client = Path(tmp)
            src = client / "crates/lander/src"
            src.mkdir(parents=True)
            for dual, tls in [(False, False), (True, False), (True, True)]:
                proof = "    ResourceLimit(String)," if dual else "    ResourceLimit,"
                provider = "    pub sgx_only: bool," if dual else ""
                if tls:
                    provider += "\n    pub tls: Option<TlsFiles>,"
                (src / "proof.rs").write_text(proof)
                (src / "raiko2.rs").write_text(provider)
                observer = publication.provider_fixture(client, "publication.rs")
                service = publication.provider_fixture(client, "proof_service.rs")
                if dual:
                    self.assertIn('Some(ProofError::ResourceLimit("too large".into()))', observer)
                    self.assertIn("Err(ProofError::ResourceLimit(_))", service)
                    self.assertEqual(service.count("sgx_only: true,"), 1)
                    pair = publication.provider_fixture(client, "proof_pair.rs")
                    self.assertEqual(pair.count("sgx_only: mode == 7,"), 1)
                    for text in [pair, service]:
                        self.assertEqual(text.count("tls: None,"), int(tls))
                    if not tls:
                        self.assertEqual(pair, (publication.HERE / "proof_pair.rs").read_text())
                else:
                    with self.assertRaisesRegex(SystemExit, "predates paired"):
                        publication.provider_fixture(client, "proof_pair.rs")
                    for name, result in [("publication.rs", observer), ("proof_service.rs", service)]:
                        self.assertEqual(result, (publication.HERE / name).read_text())
                self.assertEqual((src / "proof.rs").read_text(), proof)
                self.assertEqual((src / "raiko2.rs").read_text(), provider)

    def test_unknown_or_mixed_lander_interfaces_fail_before_replay(self):
        with TemporaryDirectory() as tmp:
            client = Path(tmp)
            src = client / "crates/lander/src"
            src.mkdir(parents=True)
            for variant, option in [("ResourceLimit(u64),", False), ("ResourceLimit,", True),
                                    ("ResourceLimit(String),", False),
                                    ("ResourceLimit,\nResourceLimit(String),", True)]:
                (src / "proof.rs").write_text(variant)
                (src / "raiko2.rs").write_text("pub sgx_only: bool," if option else "")
                with self.subTest(variant=variant), self.assertRaisesRegex(SystemExit, "interface"):
                    publication.provider_fixture(client, "publication.rs")

    def test_unrecognized_tls_options_fail_even_for_paired_requests(self):
        with TemporaryDirectory() as tmp:
            client = Path(tmp)
            src = client / "crates/lander/src"
            src.mkdir(parents=True)
            tls = "pub tls: Option<TlsFiles>,"
            dual = "pub sgx_only: bool,"
            for paired, fields in [(False, [tls]), (True, [dual, "pub tls: bool,"]),
                                   (True, [dual, tls, tls])]:
                (src / "proof.rs").write_text("ResourceLimit(String)," if paired else "ResourceLimit,")
                (src / "raiko2.rs").write_text("\n".join(fields))
                with self.subTest(fields=fields), self.assertRaisesRegex(SystemExit, "interface"):
                    publication.provider_fixture(client, "proof_pair.rs")
