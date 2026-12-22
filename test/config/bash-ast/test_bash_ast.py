#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Python contract tests for the bash AST sidecar (src/bash_ast.py).

Run with the test virtual environment interpreter:
    <venv python> -I -B test/config/bash-ast/test_bash_ast.py

The sidecar is a newline-delimited JSON service.  Every test sends one request
line and compares the answer with a golden file in ./golden/.

Golden file format
------------------
    {
      "case": "BA-S1-06",
      "request": { "id": "BA-S1-06", "text": "echo 'x>y' > /etc/motd" },
      "expect": { ... projection of the answer ... }
    }

The projection is a subset match:
  * an object requires every listed key in the answer (extra keys are fine);
  * a list requires the same length and element-wise subset match;
  * scalars require equality;
  * a key "<field>_count" compares len(answer[<field>]) exactly;
  * a key "<field>_contains" requires every listed projection to match at
    least one element of answer[<field>];
  * a key "<field>_not_contains" requires no listed projection to match any
    element of answer[<field>].

Arithmetic operand projections use {"type": "...", "value": ...} where type is
one of number, name, special, string, substitution, indirect, other.

Redirect contract: redirects[].fd is an integer or null (for example 2 for
"2>/dev/null" and 0 for "0< file.txt"); it is never a string.
"""

import json
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SIDECAR = os.path.join(REPO_ROOT, "src", "bash_ast.py")
GOLDEN_DIR = os.path.join(HERE, "golden")

TOTAL = 0
PASSED = 0
FAILED = 0
FAILURES = []


def record(ok, name, detail=""):
    global TOTAL, PASSED, FAILED
    TOTAL += 1
    if ok:
        PASSED += 1
        print("PASS  " + name)
    else:
        FAILED += 1
        FAILURES.append((name, detail))
        print("FAIL  " + name)
        if detail:
            print("      " + detail)


def _fmt(value):
    try:
        return json.dumps(value, ensure_ascii=True)[:600]
    except Exception:
        return repr(value)[:600]


def project_matches(actual, expected, path="$"):
    """Return a list of mismatch strings (empty means match)."""
    errors = []
    if isinstance(expected, dict):
        if not isinstance(actual, dict):
            return ["%s: expected object, got %s" % (path, type(actual).__name__)]
        for key, ev in expected.items():
            if key.endswith("_not_contains"):
                field = key[: -len("_not_contains")]
                if field not in actual or not isinstance(actual[field], list):
                    errors.append("%s.%s: missing or not a list" % (path, field))
                    continue
                for item in ev:
                    for idx, av in enumerate(actual[field]):
                        if not project_matches(av, item):
                            errors.append("%s.%s[%d]: must not match %s" % (path, field, idx, _fmt(item)))
                            break
            elif key.endswith("_contains"):
                field = key[: -len("_contains")]
                if field not in actual or not isinstance(actual[field], list):
                    errors.append("%s.%s: missing or not a list" % (path, field))
                    continue
                for item in ev:
                    if not any(not project_matches(av, item) for av in actual[field]):
                        errors.append("%s.%s: no element matches %s (actual=%s)" % (
                            path, field, _fmt(item), _fmt(actual[field])))
            elif key.endswith("_count"):
                field = key[: -len("_count")]
                if field not in actual or not isinstance(actual[field], list):
                    errors.append("%s.%s: missing or not a list" % (path, field))
                    continue
                if len(actual[field]) != ev:
                    errors.append("%s.%s: count %d != expected %s" % (
                        path, field, len(actual[field]), ev))
            else:
                if key not in actual:
                    errors.append("%s.%s: missing key (actual keys=%s)" % (
                        path, key, sorted(actual.keys()) if isinstance(actual, dict) else "?"))
                else:
                    errors.extend(project_matches(actual[key], ev, path + "." + key))
        return errors
    if isinstance(expected, list):
        if not isinstance(actual, list):
            return ["%s: expected list, got %s" % (path, type(actual).__name__)]
        if len(actual) != len(expected):
            return ["%s: list length %d != expected %d (actual=%s)" % (
                path, len(actual), len(expected), _fmt(actual))]
        for idx, (av, ev) in enumerate(zip(actual, expected)):
            errors.extend(project_matches(av, ev, "%s[%d]" % (path, idx)))
        return errors
    if actual != expected:
        return ["%s: %s != expected %s" % (path, _fmt(actual), _fmt(expected))]
    return []


class Sidecar(object):
    def __init__(self):
        if not os.path.isfile(SIDECAR):
            raise RuntimeError("sidecar not found: " + SIDECAR)
        self.proc = subprocess.Popen(
            [sys.executable, "-I", "-X", "utf8", SIDECAR],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=REPO_ROOT,
        )

    def send_raw(self, line):
        self.proc.stdin.write((line + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        raw = self.proc.stdout.readline()
        if not raw:
            err = b""
            try:
                err = self.proc.stderr.read()
            except Exception:
                pass
            raise RuntimeError("sidecar closed stdout; stderr=" + err.decode("utf-8", "replace")[:800])
        text = raw.decode("utf-8", "replace").strip()
        try:
            return json.loads(text)
        except Exception as exc:
            raise RuntimeError("invalid JSON answer (%s): %s" % (exc, text[:400]))

    def send(self, obj):
        return self.send_raw(json.dumps(obj, ensure_ascii=True, separators=(",", ":")))

    def close(self):
        try:
            self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=5)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass


def load_golden(path):
    with open(path, "r", encoding="utf-8") as handle:
        return json.load(handle)


def main():
    if not os.path.isfile(SIDECAR):
        print("FAIL  sidecar missing: " + SIDECAR)
        print("Total: 1  Passed: 0  Failed: 1")
        return 1

    sidecar = None
    try:
        sidecar = Sidecar()
    except Exception as exc:
        print("FAIL  sidecar start: %s" % exc)
        print("Total: 1  Passed: 0  Failed: 1")
        return 1

    try:
        # Handshake (BA-S1-01 is compared through its golden file below too).
        try:
            hello = sidecar.send({"op": "hello"})
        except Exception as exc:
            record(False, "BA-S1-01 handshake", str(exc))
            hello = None
        if hello is not None:
            record(hello.get("ok") is True and hello.get("protocol") == 1,
                   "BA-S1-01 handshake",
                   "answer=" + _fmt(hello))

        # Golden files in deterministic name order.
        names = sorted(n for n in os.listdir(GOLDEN_DIR) if n.endswith(".json"))
        for name in names:
            case = name[:-5]
            if case == "BA-S1-01":
                pass
            golden = load_golden(os.path.join(GOLDEN_DIR, name))
            req = golden["request"]
            if "id" not in req and req.get("op") != "hello":
                req = dict(req)
                req["id"] = case
            try:
                answer = sidecar.send(req)
                if req.get("op") != "hello" and "id" in req:
                    if answer.get("id") != req.get("id"):
                        record(False, case, "answer id mismatch: " + _fmt(answer))
                        continue
                mismatches = project_matches(answer, golden["expect"])
                record(len(mismatches) == 0, case, "; ".join(mismatches[:6]))
            except Exception as exc:
                record(False, case, str(exc))

        # BA-S1-25: text larger than max_text_bytes (default 65536).
        try:
            big = "x" * 70000
            ans = sidecar.send({"id": "BA-S1-25", "text": big})
            errs = project_matches(ans, {"id": "BA-S1-25", "ok": False,
                                         "errors_contains": [{"kind": "too_large"}]})
            record(len(errs) == 0, "BA-S1-25 too_large", "; ".join(errs[:4]))
        except Exception as exc:
            record(False, "BA-S1-25 too_large", str(exc))

        # BA-S1-27: malformed request line -> ok false, helper_exception, process survives.
        try:
            ans = sidecar.send_raw("{not-json")
            errs = project_matches(ans, {"ok": False,
                                         "errors_contains": [{"kind": "helper_exception"}]})
            nxt = sidecar.send({"id": "BA-S1-27-after", "text": "echo ok"})
            errs += project_matches(nxt, {"id": "BA-S1-27-after", "ok": True})
            record(len(errs) == 0, "BA-S1-27 malformed_line", "; ".join(errs[:4]))
        except Exception as exc:
            record(False, "BA-S1-27 malformed_line", str(exc))

        # BA-S1-28: 100 requests in one process -> 100 answers, same order and ids.
        try:
            sent_ids = ["r%d" % i for i in range(100)]
            for rid in sent_ids:
                sidecar.proc.stdin.write((json.dumps({"id": rid, "text": "echo %s" % rid}) + "\n").encode("utf-8"))
            sidecar.proc.stdin.flush()
            got_ids = []
            ok_all = True
            for _ in sent_ids:
                raw = sidecar.proc.stdout.readline()
                if not raw:
                    ok_all = False
                    break
                ans = json.loads(raw.decode("utf-8", "replace"))
                got_ids.append(ans.get("id"))
                if ans.get("ok") is not True:
                    ok_all = False
            record(ok_all and got_ids == sent_ids, "BA-S1-28 100_requests",
                   "got=%d ids_match=%s" % (len(got_ids), got_ids == sent_ids))
        except Exception as exc:
            record(False, "BA-S1-28 100_requests", str(exc))

        # BA-S1-36: surrogate and out-of-range code points in $'...' are grammar_gap; process survives.
        try:
            errs = []
            a = sidecar.send_raw(r"""{"id":"BA-S1-36a","text":"$'\\ud800'"}""")
            errs += project_matches(a, {"id": "BA-S1-36a", "ok": False,
                                        "errors_contains": [{"kind": "grammar_gap"}]})
            b = sidecar.send_raw(r"""{"id":"BA-S1-36b","text":"$'\\Uffffffff'"}""")
            errs += project_matches(b, {"id": "BA-S1-36b", "ok": False,
                                        "errors_contains": [{"kind": "grammar_gap"}]})
            c = sidecar.send({"id": "BA-S1-36c", "text": "echo ok"})
            errs += project_matches(c, {"id": "BA-S1-36c", "ok": True})
            record(len(errs) == 0, "BA-S1-36 invalid_code_points", "; ".join(errs[:4]))
        except Exception as exc:
            record(False, "BA-S1-36 invalid_code_points", str(exc))

        # BA-S1-29..55 (already covered by golden files); verify every numbered
        # case has a golden or a special test above.
        expected_cases = ["BA-S1-%02d" % i for i in range(1, 68)]
        covered = set(n[:-5] for n in names)
        covered.update(["BA-S1-01", "BA-S1-25", "BA-S1-27", "BA-S1-28", "BA-S1-36"])
        missing = [c for c in expected_cases if c not in covered]
        record(len(missing) == 0, "BA-S1 coverage", "missing=" + ",".join(missing))
    finally:
        sidecar.close()

    print("")
    print("Total: %d  Passed: %d  Failed: %d" % (TOTAL, PASSED, FAILED))
    if FAILED:
        print("Failed checks:")
        for name, detail in FAILURES:
            print("  - %s: %s" % (name, detail))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
