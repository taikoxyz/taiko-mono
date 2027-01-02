"""Find reachable states with a pending Progress obligation in the bounded Etna model."""

import argparse
from collections import defaultdict
from pathlib import Path
import re
import shutil
import subprocess
from tempfile import TemporaryDirectory
import xml.etree.ElementTree as ET


HERE = Path(__file__).resolve().parent


def check_resume(body, names):
    # The temporal example below refers to these two operators. A change to
    # the implication must not leave the example checking a different premise.
    def shape(node):
        if node.tag != "OpApplNode":
            return None
        op = names.get(node.findtext("operator/*/UID"))
        children = tuple(shape(c) for c in node.find("operands"))
        return (op, *children) if children else op

    if shape(body) != ("=>", "ResumeInputs", ("<>", ("[]", "AtLatest"))):
        raise ValueError("Review the pending restart example for the new ResumeProgress")


def observers(tree, work):
    """Walk SANY's conjunction of named, optionally quantified leads-to properties."""
    context = {entry[0].text: entry[1] for entry in tree.find("context")}
    names = {uid: node.findtext("uniquename") for uid, node in context.items()}
    domains, checks, sites = [], [], set()

    def name(node):
        return names[node.findtext("operator/*/UID")]

    def source(node):
        # SANY locations have inclusive, one-based coordinates. Keep the parsed operand
        # boundaries, including e.g. /\ in an antecedent and CASE in a call argument.
        # Joining lines would change the grouping of an indented junction list.
        if any(name(n) in ("$ConjList", "$DisjList") for n in node.iter("OpApplNode")):
            raise ValueError("Cannot inline an indentation-sensitive Progress operand")
        pos = node.find("location")
        module = work / (pos.findtext("filename") + ".tla")
        first, last = (int(pos.findtext("line/" + key)) for key in ("begin", "end"))
        start, stop = (int(pos.findtext("column/" + key)) for key in ("begin", "end"))
        lines = module.read_text().splitlines()[first - 1:last]
        if any("\t" in line or "\\*" in line or not line.isascii() for line in lines):
            raise ValueError(f"Unsupported source span in {module.name} at {first}")
        lines[-1] = lines[-1][:stop]
        lines[0] = lines[0][start - 1:]
        return " ".join(line.strip() for line in lines)

    def visit(node, scope="", suffix=""):
        op, args = name(node), node.find("operands")
        if op in ("$ConjList", "\\land"):
            for child in args:
                visit(child, scope, suffix)
        elif op == "$BoundedForall" and not suffix:
            symbol, = node.find("boundSymbols")
            param, values = symbol
            var = names[param.findtext("UID")]
            visit(args[0], scope + f"\\A {var} \\in ({source(values)}) : ",
                  f' \\o "@" \\o ToString({var})')
        elif op == "~>":
            pos = node.find("location")
            site = pos.findtext("filename") + ".tla:" + pos.findtext("line/begin")
            if site in sites:
                raise ValueError(f"Ambiguous Progress clause at {site}")
            sites.add(site)
            trigger, goal = map(source, args)
            # Evaluate the actual bound per configuration even when the trigger never fires.
            domains.append(f'ASSUME {scope}PrintT("Case {site}"{suffix})')
            checks.append(
                f'    /\\ {scope}IF ({trigger}) THEN '
                f'PrintT((IF ({goal}) THEN "Met " ELSE "Due ") \\o "{site}"{suffix}) ELSE TRUE'
            )
        elif not scope and node.find("operator/UserDefinedOpKindRef") is not None:
            called = context[node.findtext("operator/UserDefinedOpKindRef/UID")]
            params = [names[p.findtext("FormalParamNodeRef/UID")]
                      for p in called.findall("params/leibnizparam")]
            bindings = " ".join(f"{k} == ({source(v)})" for k, v in zip(params, args, strict=True))
            visit(called.find("body")[0], f"LET {bindings} IN " if bindings else "")
        else:
            raise ValueError(f"Unsupported Progress expression {op}")

    def formula(operator):
        root, = (node for node in context.values()
                 if node.tag == "UserDefinedOpKind" and node.findtext("uniquename") == operator)
        return root.find("body")[0]

    check_resume(formula("ResumeProgress"), names)
    visit(formula("Progress"))
    if not sites or len(sites) != sum(name(n) == "~>" for n in tree.iter("OpApplNode")):
        raise ValueError("Expected every leads-to clause in Etna to occur once under Progress")
    body = "\n".join([*domains, "Observed ==", *checks])
    return sites, body


def classify(sites, outputs):
    pending, seen, domain = defaultdict(set), set(), set()
    for scenario, output in outputs.items():
        markers = defaultdict(set)
        for kind, key in re.findall(r'^"(Case|Due|Met) ([^"]+)"$', output, re.MULTILINE):
            markers[kind].add(key)
        if not (markers["Met"] | markers["Due"]) <= markers["Case"]:
            raise ValueError(f"Unknown Progress instance in {scenario}")
        domain.update(markers["Case"])
        seen.update(markers["Met"])
        for key in markers["Due"]:
            pending[key].add(scenario)
    if {key.split("@")[0] for key in domain} != sites:
        raise ValueError("Progress domains do not cover the parsed clauses")
    return pending, seen - pending.keys(), domain - seen - pending.keys()


def state_config(path):
    # The resume example relies on testing one negative property in isolation.
    # Reject changes to the configuration grammar that could leave another one active.
    lines = path.read_text().splitlines()
    if "PROPERTY Progress" not in lines or "SPECIFICATION Spec" not in lines:
        raise ValueError(f"Missing Spec or Progress in {path.name}")
    if path.stem == "JoinRefresh" and "PROPERTY ResumeProgress" not in lines:
        raise ValueError("Missing ResumeProgress in JoinRefresh")
    keep = []
    for line in lines:
        if re.fullmatch(r"PROPERTY \w+", line):
            continue
        if line not in (f'CONSTANT Scenario = "{path.stem}"', "SPECIFICATION Spec") and not re.fullmatch(
            r"INVARIANT \w+", line
        ):
            raise ValueError(f"Unsupported directive in {path.name} {line!r}")
        keep.append(line)
    return "\n".join(keep) + "\n"


def resume_example(code, output):
    return (code == 13 and "Error: Temporal properties were violated." in output.splitlines()
            and "Error: The following behavior constitutes a counter-example:" in output.splitlines())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path, help="path to tla2tools.jar")
    jar = parser.parse_args().jar.resolve(strict=True)
    with TemporaryDirectory() as directory:
        work = Path(directory)
        for path in HERE.glob("*.tla"):
            shutil.copyfile(path, work / path.name)
        java = ["java", "-XX:+UseParallelGC", "-Xmx768m", f"-Djava.io.tmpdir={work}", "-cp", str(jar)]
        xml = subprocess.check_output(
            [*java, "tla2sany.xml.XMLExporter", "-o", "-I", ".", "Etna.tla"], cwd=work, timeout=60
        )
        sites, body = observers(ET.fromstring(xml), work)
        module = "---- MODULE Probe ----\nEXTENDS Etna, TLC\n"
        (work / "Probe.tla").write_text(module + body + "\n====\n")

        def run(config):
            (work / "Probe.cfg").write_text(config)
            return subprocess.run(
                [*java, "tlc2.TLC", "-workers", "1", "Probe"], cwd=work, timeout=600,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            )

        outputs = {}
        for path in sorted(HERE.glob("*.cfg")):
            print(f"Checking {path.stem}", flush=True)
            result = run(state_config(path) + "INVARIANT Observed\n")
            if result.returncode or "Model checking completed. No error has been found." not in result.stdout:
                raise SystemExit(result.stdout[-2000:])
            outputs[path.stem] = "\n".join({line for line in result.stdout.splitlines() if line.startswith('"')})
        pending, met, absent = classify(sites, outputs)
        for key in sorted(pending):
            print(key, "pending in", *sorted(pending[key]))
        print(f"{len(outputs)} scenarios, {len(sites)} clauses, {len(pending)} pending instances")
        if met or absent:
            raise SystemExit(f"Already met only {sorted(met)}, never triggered {sorted(absent)}")

        # ResumeInputs is temporal. Ask for a single fair behavior with an unfinished
        # restart, using just the negation of that example as the temporal property.
        (work / "Probe.tla").write_text(
            module + "NoPendingResume == ~(ResumeInputs /\\ <>(boot.resumeAt # 0 /\\ ~AtLatest))\n====\n"
        )
        result = run(state_config(HERE / "JoinRefresh.cfg") + "PROPERTY NoPendingResume\n")
        if not resume_example(result.returncode, result.stdout):
            raise SystemExit("No pending resume example\n" + result.stdout[-2000:])
        print("JoinRefresh admits an unfinished restart under ResumeInputs")


if __name__ == "__main__":
    main()
