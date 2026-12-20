"""Unit tests for src/py_ast_check.py (Slice 3 of the 2026-12-18 design v6 / spec v6).

Contract pinned here:
  * module path: src/py_ast_check.py
  * function: check_source(code, cwd="", allowed_modules=None,
      allowed_calls_extra=None, denied_calls=None) -> dict with keys
      parse_ok (bool), safe (bool), offense (str, present when not safe)
  * CLI: reads UTF-8 JSON on stdin (keys code, cwd, allowed_modules,
      allowed_calls_extra, denied_calls), writes ONE line of UTF-8 JSON on
      stdout, exit code 0.
  * module constants exercised by the reflection checks below:
      QUALIFIED_CALL_ALLOWLIST, DATA_ATTR_ALLOWLIST, PURE_FIRSTCLASS_CALLABLES,
      SAFE_CLASS_CONSTRUCTORS, SAFE_INSTANCE_METHODS, SAFE_DATA_ATTR_NAMES,
      PURE_BOUND_STR_METHODS, SAFE_VALUE_BUILTINS

Run: python -I -B test_py_ast_check.py -v   (from this fixture directory)
"""

import importlib
import json
import os
import subprocess
import sys
import tempfile
import types
import unittest

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SRC_DIR = os.path.join(REPO_ROOT, "src")
CHECKER_PATH = os.path.join(SRC_DIR, "py_ast_check.py")
if SRC_DIR not in sys.path:
    sys.path.insert(0, SRC_DIR)

import py_ast_check  # noqa: E402  (RED until Slice 3 creates src/py_ast_check.py)

ALLOWED_MODULES = [
    "ast", "base64", "binascii", "bisect", "collections", "copy", "csv",
    "datetime", "decimal", "difflib", "fnmatch", "fractions", "functools",
    "glob", "gzip", "hashlib", "hmac", "html", "importlib.metadata", "io",
    "ipaddress", "itertools", "json", "math", "ntpath", "operator", "os",
    "os.path", "pathlib", "platform", "posixpath", "pprint", "re", "shlex",
    "shutil", "stat", "string", "struct", "sys", "textwrap", "time",
    "tomllib", "unicodedata", "urllib.parse", "uuid",
    "xml.etree.ElementTree", "zlib",
]


def check(code, cwd=""):
    return py_ast_check.check_source(
        code,
        cwd=cwd,
        allowed_modules=list(ALLOWED_MODULES),
        allowed_calls_extra=[],
        denied_calls=[],
    )


def _resolve_dotted(path):
    parts = path.split(".")
    mod = None
    split_at = 0
    for i in range(len(parts), 0, -1):
        candidate = ".".join(parts[:i])
        try:
            mod = importlib.import_module(candidate)
            split_at = i
            break
        except Exception:
            continue
    if mod is None:
        return None
    obj = mod
    for part in parts[split_at:]:
        if not hasattr(obj, part):
            return None
        obj = getattr(obj, part)
    return obj


class TestAllowCases(unittest.TestCase):
    SAFE_SNIPPETS = [
        "import sys; print(sys.version)",
        "import json; print(json.dumps({'a': 1}))",
        "import os; sorted(paths, key=os.path.basename)",
        "list(map(str.strip, lines))",
        "from pathlib import Path; print(isinstance(p, Path))",
        "from pathlib import Path; list(map(Path, ['a', 'b']))",
        "iter([1, 2])",
        "from pathlib import Path; p = Path('x'); print(p.name)",
        "s = 'a'; print(s.lower)",
        "try:\n    1 / 0\nexcept Exception as e:\n    print(type(e).__name__)",
        "from pathlib import Path; print(Path.home(), Path.cwd())",
        "d = {'a': 1}; d.copy()",
        "print('abc'.replace('a', 'b'))",
        "print('abc'.replace('a', 'b', 1))",
        "open('a.txt')",
        "open('a.txt', 'rb')",
        "from pathlib import Path; print(Path('a.txt').open('r', encoding='utf-8'))",
        "d = {}; d['k'] = 1",
        "a, *rest = [1, 2, 3]",
        "import sys; print(sys.platform.startswith('win'))",
        "import sys; print(sys.version.split()[0])",
        "import sys; print(sys.version_info.major)",
        "import os; print(os.sep.join(['a', 'b']))",
        "import sys, json; print(json.load(sys.stdin)['k'])",
        "from pathlib import Path; p = Path('x'); print(p.read_text())",
        "def f(x):\n    return x + 1\nprint(f(1))",
        "with open('a.txt') as f:\n    print(f.read())",
        "import datetime; print(datetime.datetime.now())",
        "print(f'{1 + 2}')",
        "import os; print(os.environ.get('KEY'))",
        "import base64; print(base64.b64encode(b'x'))",
        "import hashlib; print(hashlib.sha256(b'x').hexdigest())",
        "import shutil; print(shutil.which('git'))",
        "import re; print(re.sub('a', 'b', 'aaa'))",
        "import re; print(re.compile('a').search('a'))",
        "import json; print(json.load(open('a.txt')))",
        "import uuid; print(uuid.uuid4())",
        "import ipaddress; print(ipaddress.ip_address('1.2.3.4').is_private)",
        "import math; print(math.sqrt(4), math.pi)",
        "from decimal import Decimal; print(Decimal('1.5'))",
        "from os import getcwd; print(getcwd())",
        "f = lambda x: x + 1",
        "x = [i for i in range(3)]; print(x)",
        "while True:\n    break",
        "import sys; sys.exit(0)",
        "import os; print(os.path.exists('x'))",
        "print('a'.join(['b', 'c']))",
        "from pathlib import Path; print(Path('x').stat().st_size)",
        "import struct; print(struct.pack('I', 1))",
        "import urllib.parse; print(urllib.parse.quote('a b'))",
        "import functools; print(functools.reduce(lambda a, b: a + b, [1, 2]))",
        "import operator; print(operator.itemgetter(0))",
        "import collections; print(collections.Counter('aab'))",
        "import itertools; print(list(itertools.islice([1, 2, 3], 2)))",
        "import gzip; print(gzip.decompress(b'x'))",
        "import zlib; print(zlib.decompress(b'x'))",
        "x = 1\nmatch x:\n    case 1:\n        print(1)",
    ]

    def test_safe_snippets(self):
        for code in self.SAFE_SNIPPETS:
            with self.subTest(code=code):
                r = check(code)
                self.assertTrue(r.get("parse_ok"), r)
                self.assertTrue(r.get("safe"), "%r -> %r" % (code, r))


class TestUnsafeCases(unittest.TestCase):
    UNSAFE_SNIPPETS = [
        "import os; os.system('calc')",
        "import os; os.remove('x')",
        "import shutil; shutil.rmtree('x')",
        "list(map(exec, ['...']))",
        "list(map(open, ['x', 'w']))",
        "import os; sorted(f, key=os.remove)",
        "import json, os; json.loads(s, object_hook=os.remove)",
        "import re, shutil; re.sub('.', shutil.rmtree, s)",
        "from pathlib import Path; list(map(Path('x').write_text, ['pwn']))",
        "from pathlib import Path; sorted([True], key=Path('x').unlink)",
        "from pathlib import Path; iter(Path('x').unlink, 1)",
        "from pathlib import Path; p = Path('x'); list(map(p.open, ['w']))",
        "(lambda: 1)()",
        "funcs[0]()",
        "import functools; functools.partial(print, 'x')()",
        "import operator; operator.methodcaller('unlink')(p)",
        "import operator; operator.call(print, 'x')",
        "def deco(f):\n    return f\n@deco\ndef f():\n    pass",
        "import os; os.path.os.system('x')",
        "import platform; platform.os.system('x')",
        "import sys; sys.modules['os'].replace('a', 'b')",
        "import sys; sys.modules['shutil'].copy('a', 'b')",
        "t = type(p); t.replace(p, 'b')",
        "type(p).replace(p, 'b')",
        "type('Dyn', (), {})",
        "print(type(e))",
        "import pathlib; P = pathlib.Path; P.replace(p, 'b')",
        "from pathlib import Path; p = Path('x'); p.copy('dst')",
        "from pathlib import Path; Path('a').replace('b')",
        "'abc'.replace(*args)",
        "open('a.txt', 'w')",
        "open('a.txt', 'r+')",
        "open('a.txt', mode='w')",
        "from pathlib import Path; Path('a.txt').open('wb')",
        "open('a.txt', opener=o)",
        "import os; d = {}; d = os.environ; d['X'] = '1'",
        "import os; os.environ['X'] = '1'",
        "import shutil; print(f\"{shutil.rmtree('x')}\")",
        "import os\nif False:\n    os.remove('x')",
        "().__class__.__bases__[0].__subclasses__()",
        "from os import system; system('x')",
        "from os import *",
        "__import__('os')",
        "getattr(os, 'system')",
        "globals()",
        "locals()",
        "eval('1')",
        "compile('1', '', 'eval')",
        "exec('x')",
        "input()",
        "breakpoint()",
        "exit()",
        "class A:\n    pass",
        "async def f():\n    pass",
        "async def f():\n    await g()",
        "del x",
        "global x",
        "import importlib.util; importlib.util.find_spec('os')",
        "import socket; socket.socket()",
        "import uuid; uuid.uuid1()",
        "import platform; platform.uname()",
        "import platform; platform.architecture()",
        "import platform; platform.processor()",
        "from pathlib import Path; Path('x').write_text('y')",
        "from pathlib import Path; Path('x').mkdir()",
        "from pathlib import Path; Path('x').unlink()",
        "import gzip; gzip.open('a.gz')",
        "import sys; sys.modules",
        "import os; os.environ.pop('X')",
        "from pathlib import Path; p = Path('x'); p.rename('y')",
        "import shutil; shutil.copy('a', 'b')",
        "import shutil; shutil.disk_usage('.')",
        "import importlib.util",
        "import sys; sys.path.append('x')",
        "import os; os.chdir('.')",
        "import os; os.makedirs('x')",
        "import json; json.dump([], f)",
        "import time; time.sleep(0)",
        "import os; os.remove('x'); os.system('y')",
    ]

    def test_unsafe_snippets(self):
        for code in self.UNSAFE_SNIPPETS:
            with self.subTest(code=code):
                r = check(code)
                self.assertTrue(r.get("parse_ok"), r)
                self.assertFalse(r.get("safe"), "%r unexpectedly safe: %r" % (code, r))
                self.assertTrue(isinstance(r.get("offense"), str) and r.get("offense"), r)

    def test_offense_includes_line_number_when_available(self):
        r = check("import os\nos.system('calc')\n")
        self.assertFalse(r.get("safe"), r)
        self.assertIn("line", r.get("offense", "").lower(), r)


class TestSyntaxAndShape(unittest.TestCase):
    def test_syntax_error(self):
        r = check("def (")
        self.assertFalse(r.get("parse_ok"), r)
        self.assertFalse(r.get("safe"), r)
        self.assertTrue(r.get("offense", "").startswith("SyntaxError"), r)

    def test_offense_is_string(self):
        r = check("import os; os.system('x')")
        self.assertIsInstance(r.get("offense"), str)


class TestCwdShadowing(unittest.TestCase):
    def test_py_file_shadow(self):
        with tempfile.TemporaryDirectory() as td:
            with open(os.path.join(td, "enum.py"), "w", encoding="utf-8") as f:
                f.write("x = 1\n")
            r = check("import pathlib\n", cwd=td)
            self.assertTrue(r.get("parse_ok"), r)
            self.assertFalse(r.get("safe"), r)
            self.assertIn("shadows stdlib module", r.get("offense", ""))
            self.assertIn("enum", r.get("offense", ""))

    def test_pyd_file_shadow(self):
        with tempfile.TemporaryDirectory() as td:
            with open(os.path.join(td, "re.cp313-win_amd64.pyd"), "wb") as f:
                f.write(b"\x00")
            r = check("import json\n", cwd=td)
            self.assertFalse(r.get("safe"), r)
            self.assertIn("shadows stdlib module", r.get("offense", ""))
            self.assertIn("re", r.get("offense", ""))

    def test_package_dir_shadow(self):
        with tempfile.TemporaryDirectory() as td:
            pkg = os.path.join(td, "json")
            os.makedirs(pkg)
            with open(os.path.join(pkg, "__init__.py"), "w", encoding="utf-8") as f:
                f.write("x = 1\n")
            r = check("import json\n", cwd=td)
            self.assertFalse(r.get("safe"), r)
            self.assertIn("shadows stdlib module", r.get("offense", ""))
            self.assertIn("json", r.get("offense", ""))

    def test_namespace_dir_without_init_is_not_a_shadow(self):
        with tempfile.TemporaryDirectory() as td:
            os.makedirs(os.path.join(td, "json"))
            r = check("import json\n", cwd=td)
            self.assertTrue(r.get("safe"), r)

    def test_no_imports_skips_scan(self):
        with tempfile.TemporaryDirectory() as td:
            with open(os.path.join(td, "enum.py"), "w", encoding="utf-8") as f:
                f.write("x = 1\n")
            r = check("print(1)\n", cwd=td)
            self.assertTrue(r.get("safe"), r)

    def test_isolated_cwd_empty_skips_scan(self):
        with tempfile.TemporaryDirectory() as td:
            with open(os.path.join(td, "enum.py"), "w", encoding="utf-8") as f:
                f.write("x = 1\n")
            r = check("import pathlib\n", cwd="")
            self.assertTrue(r.get("safe"), r)


class TestAllowlistShape(unittest.TestCase):
    def _get(self, name):
        self.assertTrue(hasattr(py_ast_check, name), "py_ast_check.%s missing" % name)
        return getattr(py_ast_check, name)

    def test_required_constants_exist(self):
        for name in (
            "QUALIFIED_CALL_ALLOWLIST",
            "DATA_ATTR_ALLOWLIST",
            "PURE_FIRSTCLASS_CALLABLES",
            "SAFE_CLASS_CONSTRUCTORS",
            "SAFE_INSTANCE_METHODS",
            "SAFE_DATA_ATTR_NAMES",
            "PURE_BOUND_STR_METHODS",
            "SAFE_VALUE_BUILTINS",
        ):
            value = self._get(name)
            self.assertIsInstance(value, (set, frozenset, list, tuple), name)

    def test_no_wildcards_in_allowlists(self):
        for name in (
            "QUALIFIED_CALL_ALLOWLIST",
            "DATA_ATTR_ALLOWLIST",
            "PURE_FIRSTCLASS_CALLABLES",
            "SAFE_CLASS_CONSTRUCTORS",
            "SAFE_INSTANCE_METHODS",
            "SAFE_DATA_ATTR_NAMES",
            "PURE_BOUND_STR_METHODS",
        ):
            for entry in self._get(name):
                self.assertNotIn("*", str(entry), "%s contains wildcard entry %r" % (name, entry))

    def test_zero_qualified_entries_resolve_to_module_type(self):
        for entry in self._get("QUALIFIED_CALL_ALLOWLIST"):
            obj = _resolve_dotted(entry)
            self.assertNotIsInstance(obj, types.ModuleType, "allowlist entry %r resolves to a module" % (entry,))

    def test_forbidden_calls_absent_from_qualified_allowlist(self):
        entries = {str(e).lower() for e in self._get("QUALIFIED_CALL_ALLOWLIST")}
        for bad in (
            "os.system", "os.remove", "shutil.rmtree", "functools.partial",
            "operator.call", "operator.methodcaller", "uuid.uuid1",
            "platform.uname", "platform.architecture", "platform.processor",
            "importlib.util.find_spec", "gzip.open", "os.environ.pop",
            "os.mkdir", "os.makedirs", "os.chdir", "shutil.copy",
        ):
            self.assertNotIn(bad, entries, "forbidden call %r present in QUALIFIED_CALL_ALLOWLIST" % bad)

    def test_expected_safe_calls_present(self):
        entries = {str(e).lower() for e in self._get("QUALIFIED_CALL_ALLOWLIST")}
        for good in (
            "os.path.basename", "shutil.which", "json.loads", "pathlib.path.home",
            "datetime.datetime.now", "os.getcwd", "sys.getsizeof", "re.sub",
            "hashlib.sha256",
        ):
            self.assertIn(good, entries, "safe call %r missing from QUALIFIED_CALL_ALLOWLIST" % good)

    def test_safe_value_builtins_excludes_callable_escapes(self):
        builtins_ = {str(e) for e in self._get("SAFE_VALUE_BUILTINS")}
        for bad in (
            "open", "type", "exec", "eval", "compile", "__import__", "getattr",
            "setattr", "delattr", "globals", "locals", "vars", "input",
            "breakpoint", "exit", "quit",
        ):
            self.assertNotIn(bad, builtins_, "%r must not be in SAFE_VALUE_BUILTINS" % bad)
        for good in ("abs", "all", "any", "bool", "bytes", "chr", "dict", "len", "list", "max", "min", "print", "range", "str", "sum", "tuple", "zip"):
            self.assertIn(good, builtins_, "%r missing from SAFE_VALUE_BUILTINS" % good)

    def test_bound_str_methods_and_instance_methods(self):
        bound = {str(e) for e in self._get("PURE_BOUND_STR_METHODS")}
        for m in ("lower", "upper", "strip", "lstrip", "rstrip", "splitlines"):
            self.assertIn(m, bound)
        inst = {str(e) for e in self._get("SAFE_INSTANCE_METHODS")}
        for m in ("read_text", "read_bytes", "exists", "is_file", "is_dir", "joinpath", "hexdigest", "group", "sub", "isoformat"):
            self.assertIn(m, inst)
        for m in ("write_text", "write_bytes", "unlink", "rmdir", "mkdir", "rename", "copy_into", "move", "move_into", "copy", "replace", "open"):
            self.assertNotIn(m, inst, "%r must not be in SAFE_INSTANCE_METHODS" % m)


class TestCliContract(unittest.TestCase):
    def _run(self, payload):
        proc = subprocess.run(
            [sys.executable, "-I", "-S", "-X", "utf8", CHECKER_PATH],
            input=json.dumps(payload).encode("utf-8"),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=15,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr.decode("utf-8", "replace"))
        text = proc.stdout.decode("utf-8").strip()
        self.assertEqual(len(text.splitlines()), 1, "stdout must be a single JSON line: %r" % text)
        return json.loads(text)

    def _payload(self, code, cwd=""):
        return {
            "code": code,
            "cwd": cwd,
            "allowed_modules": list(ALLOWED_MODULES),
            "allowed_calls_extra": [],
            "denied_calls": [],
        }

    def test_cli_safe(self):
        r = self._run(self._payload("import json; print(json.dumps({}))"))
        self.assertEqual(r.get("parse_ok"), True)
        self.assertEqual(r.get("safe"), True)

    def test_cli_unsafe(self):
        r = self._run(self._payload("import os; os.system('calc')"))
        self.assertEqual(r.get("parse_ok"), True)
        self.assertEqual(r.get("safe"), False)
        self.assertTrue(r.get("offense"))

    def test_cli_syntax_error(self):
        r = self._run(self._payload("def ("))
        self.assertEqual(r.get("parse_ok"), False)
        self.assertEqual(r.get("safe"), False)
        self.assertTrue(str(r.get("offense", "")).startswith("SyntaxError"))


if __name__ == "__main__":
    # Emit progress/results on stdout so PowerShell 5.1 harnesses that merge
    # stderr (2>&1) under $ErrorActionPreference='Stop' do not treat normal
    # unittest progress lines as terminating NativeCommandErrors.
    _runner = unittest.TextTestRunner(stream=sys.stdout, verbosity=2)
    unittest.main(testRunner=_runner)
