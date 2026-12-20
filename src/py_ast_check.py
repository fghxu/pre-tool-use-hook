"""Inline Python AST certification checker (spec v6 section 3.5).

Reads a UTF-8 JSON object on stdin:
    {"code": str, "cwd": str, "allowed_modules": [str],
     "allowed_calls_extra": [str], "denied_calls": [str]}
Writes ONE line of UTF-8 JSON on stdout and exits 0:
    {"parse_ok": true,  "safe": true}
    {"parse_ok": true,  "safe": false, "offense": "<reason> at line <N>"}
    {"parse_ok": false, "safe": false, "offense": "SyntaxError at line <N>"}

Importable entry point: check_source(code, cwd, allowed_modules,
allowed_calls_extra, denied_calls) -> dict.
"""

import ast
import builtins
import json
import os
import sys

_BUILTIN_NAMES = frozenset(dir(builtins))

# ---------------------------------------------------------------------------
# Frozen allowlists (spec 3.5). Zero wildcards, zero ModuleType entries.
# ---------------------------------------------------------------------------

SAFE_VALUE_BUILTINS = frozenset({
    "abs", "all", "any", "ascii", "bin", "bool", "bytes", "chr", "dict",
    "divmod", "enumerate", "Exception", "ValueError", "KeyError",
    "RuntimeError", "TypeError", "AssertionError", "float", "frozenset",
    "hash", "hex", "int", "isinstance", "issubclass", "len", "list", "max",
    "min", "oct", "ord", "pow", "print", "range", "repr", "reversed",
    "round", "set", "slice", "sorted", "str", "sum", "tuple", "zip",
    "True", "False", "None",
})

# Extra names allowed ONLY as direct Call.func (not as bare values).
EXTRA_CALL_BUILTINS = frozenset({
    "callable", "dir", "filter", "format", "hasattr", "id", "iter", "map",
    "next",
})

SAFE_CLASS_CONSTRUCTORS = frozenset({
    "pathlib.Path", "pathlib.PurePath", "pathlib.PurePosixPath",
    "pathlib.PureWindowsPath", "decimal.Decimal", "fractions.Fraction",
    "ipaddress.IPv4Address", "ipaddress.IPv6Address",
    "ipaddress.IPv4Network", "ipaddress.IPv6Network", "uuid.UUID",
    "datetime.date", "datetime.time", "datetime.datetime",
    "datetime.timedelta", "collections.Counter", "collections.deque",
})

DATA_ATTR_ALLOWLIST = frozenset({
    "os.sep", "os.altsep", "os.extsep", "os.pathsep", "os.linesep",
    "os.devnull", "os.name", "os.environ",
    "sys.version", "sys.version_info", "sys.platform", "sys.executable",
    "sys.prefix", "sys.base_prefix", "sys.exec_prefix", "sys.path",
    "sys.argv", "sys.maxsize", "sys.byteorder", "sys.stdin", "sys.stdout",
    "sys.stderr",
    "math.pi", "math.e", "math.tau", "math.inf", "math.nan",
    "string.ascii_letters", "string.ascii_lowercase", "string.ascii_uppercase",
    "string.digits", "string.hexdigits", "string.octdigits",
    "string.punctuation", "string.printable", "string.whitespace",
    "re.I", "re.IGNORECASE", "re.M", "re.MULTILINE", "re.S", "re.DOTALL",
    "re.X", "re.VERBOSE", "re.A", "re.ASCII",
    "datetime.MINYEAR", "datetime.MAXYEAR", "datetime.UTC",
    "datetime.timezone.utc",
    "stat.S_ISDIR", "stat.S_ISREG", "stat.S_ISLNK",
})

PURE_FIRSTCLASS_CALLABLES = frozenset({
    "os.path.basename", "os.path.dirname", "os.path.normpath",
    "os.path.normcase", "os.path.splitext", "os.path.isabs",
    "str.lower", "str.upper", "str.strip", "str.lstrip", "str.rstrip",
    "str.splitlines", "json.loads",
})

SAFE_DATA_ATTR_NAMES = frozenset({
    "__name__", "__file__", "__version__", "__doc__",
    "name", "stem", "suffix", "suffixes", "parent", "parents", "parts",
    "anchor", "drive", "root", "st_size", "st_mtime", "st_mtime_ns",
    "st_ctime", "st_atime", "st_mode", "st_ino", "st_dev", "st_nlink",
    "real", "imag", "numerator", "denominator", "year", "month", "day",
    "hour", "minute", "second", "microsecond", "tzinfo", "days", "seconds",
    "microseconds", "major", "minor", "micro", "releaselevel", "serial",
    "encoding", "errors", "closed", "line_buffering", "args", "code",
    "errno", "strerror", "filename", "lineno", "col_offset", "end_lineno",
    "end_col_offset", "msg", "text", "pos", "endpos", "lastindex",
    "lastgroup", "re", "string", "tag", "attrib", "tail", "scheme",
    "netloc", "path", "params", "query", "fragment", "hostname", "port",
    "username", "version", "hex", "urn", "int", "bytes", "is_private",
    "is_loopback", "is_global", "is_multicast",
})

PURE_BOUND_STR_METHODS = frozenset({
    "lower", "upper", "strip", "lstrip", "rstrip", "splitlines",
})

SAFE_INSTANCE_METHODS = frozenset({
    # String/bytes
    "split", "rsplit", "splitlines", "strip", "lstrip", "rstrip",
    "startswith", "endswith", "lower", "upper", "casefold", "title",
    "capitalize", "swapcase", "find", "rfind", "index", "rindex", "count",
    "join", "encode", "decode", "format", "format_map", "partition",
    "rpartition", "removeprefix", "removesuffix", "zfill", "ljust", "rjust",
    "center", "expandtabs", "isalnum", "isalpha", "isascii", "isdecimal",
    "isdigit", "isidentifier", "islower", "isnumeric", "isprintable",
    "isspace", "istitle", "isupper", "hex", "translate", "maketrans",
    # Dict/set/tuple reads
    "get", "keys", "values", "items", "issubset", "issuperset",
    "isdisjoint", "union", "intersection", "difference",
    "symmetric_difference",
    # Regex match/pattern
    "group", "groups", "groupdict", "start", "end", "span", "match",
    "search", "fullmatch", "findall", "finditer", "sub", "subn",
    # Path/DirEntry/IO stream reads
    "read_text", "read_bytes", "read", "readline", "readlines", "exists",
    "is_file", "is_dir", "is_symlink", "is_absolute", "is_relative_to",
    "glob", "rglob", "iterdir", "resolve", "absolute", "expanduser", "stat",
    "lstat", "with_name", "with_stem", "with_suffix", "as_posix", "as_uri",
    "joinpath", "relative_to", "getvalue", "seek", "tell", "close",
    # Datetime/ElementTree/Hash
    "isoformat", "strftime", "timestamp", "total_seconds", "astimezone",
    "date", "time", "utcoffset", "findtext", "iter", "itertext",
    "hexdigest", "digest",
})

LOCAL_CONTAINER_MUTATORS = frozenset({
    "append", "extend", "insert", "pop", "sort", "reverse", "update",
    "add", "discard", "clear",
})

QUALIFIED_CALL_ALLOWLIST = frozenset({
    # ast
    "ast.parse", "ast.walk", "ast.dump", "ast.literal_eval",
    "ast.get_docstring", "ast.unparse",
    # base64
    "base64.b64encode", "base64.b64decode", "base64.urlsafe_b64encode",
    "base64.urlsafe_b64decode", "base64.b16encode", "base64.b16decode",
    "base64.b32encode", "base64.b32decode",
    # binascii
    "binascii.hexlify", "binascii.unhexlify", "binascii.b2a_base64",
    "binascii.a2b_base64", "binascii.crc32",
    # bisect
    "bisect.bisect", "bisect.bisect_left", "bisect.bisect_right",
    # collections
    "collections.Counter", "collections.defaultdict", "collections.deque",
    "collections.OrderedDict", "collections.namedtuple",
    # copy
    "copy.copy", "copy.deepcopy",
    # csv
    "csv.reader", "csv.DictReader",
    # datetime
    "datetime.date", "datetime.time", "datetime.datetime",
    "datetime.timedelta", "datetime.timezone", "datetime.datetime.now",
    "datetime.datetime.utcnow", "datetime.datetime.fromisoformat",
    "datetime.datetime.fromtimestamp", "datetime.datetime.strptime",
    "datetime.datetime.combine", "datetime.date.today",
    "datetime.date.fromisoformat", "datetime.date.fromtimestamp",
    # decimal
    "decimal.Decimal",
    # difflib
    "difflib.unified_diff", "difflib.context_diff", "difflib.ndiff",
    "difflib.get_close_matches", "difflib.SequenceMatcher",
    # fnmatch
    "fnmatch.fnmatch", "fnmatch.fnmatchcase", "fnmatch.filter",
    "fnmatch.translate",
    # fractions
    "fractions.Fraction",
    # functools
    "functools.reduce", "functools.cmp_to_key",
    # glob
    "glob.glob", "glob.iglob", "glob.escape",
    # gzip
    "gzip.decompress",
    # hashlib
    "hashlib.md5", "hashlib.sha1", "hashlib.sha224", "hashlib.sha256",
    "hashlib.sha384", "hashlib.sha512", "hashlib.blake2b", "hashlib.blake2s",
    "hashlib.new", "hashlib.file_digest",
    # hmac
    "hmac.new", "hmac.digest", "hmac.compare_digest",
    # html
    "html.escape", "html.unescape",
    # importlib.metadata
    "importlib.metadata.version", "importlib.metadata.distribution",
    "importlib.metadata.distributions", "importlib.metadata.metadata",
    "importlib.metadata.files", "importlib.metadata.entry_points",
    "importlib.metadata.packages_distributions",
    # io
    "io.StringIO", "io.BytesIO",
    # ipaddress
    "ipaddress.ip_address", "ipaddress.ip_network",
    "ipaddress.ip_interface", "ipaddress.IPv4Address",
    "ipaddress.IPv6Address", "ipaddress.IPv4Network",
    "ipaddress.IPv6Network",
    # itertools
    "itertools.chain", "itertools.islice", "itertools.groupby",
    "itertools.product", "itertools.permutations", "itertools.combinations",
    "itertools.combinations_with_replacement", "itertools.repeat",
    "itertools.count", "itertools.cycle", "itertools.takewhile",
    "itertools.dropwhile", "itertools.filterfalse", "itertools.compress",
    "itertools.zip_longest", "itertools.batched", "itertools.pairwise",
    "itertools.starmap", "itertools.accumulate",
    # json
    "json.loads", "json.load", "json.dumps",
    # math
    "math.ceil", "math.floor", "math.trunc", "math.fabs", "math.factorial",
    "math.fmod", "math.frexp", "math.fsum", "math.gcd", "math.lcm",
    "math.isclose", "math.isfinite", "math.isinf", "math.isnan",
    "math.isqrt", "math.ldexp", "math.modf", "math.prod", "math.remainder",
    "math.exp", "math.log", "math.log2", "math.log10", "math.pow",
    "math.sqrt", "math.sin", "math.cos", "math.tan", "math.asin",
    "math.acos", "math.atan", "math.atan2", "math.degrees", "math.radians",
    "math.hypot",
    # ntpath / posixpath / os.path
    "ntpath.abspath", "ntpath.basename", "ntpath.commonpath",
    "ntpath.commonprefix", "ntpath.dirname", "ntpath.exists",
    "ntpath.expanduser", "ntpath.expandvars", "ntpath.getatime",
    "ntpath.getctime", "ntpath.getmtime", "ntpath.getsize", "ntpath.isabs",
    "ntpath.isdir", "ntpath.isfile", "ntpath.islink", "ntpath.ismount",
    "ntpath.join", "ntpath.lexists", "ntpath.normcase", "ntpath.normpath",
    "ntpath.realpath", "ntpath.relpath", "ntpath.samefile", "ntpath.split",
    "ntpath.splitext", "ntpath.splitroot",
    "posixpath.abspath", "posixpath.basename", "posixpath.commonpath",
    "posixpath.commonprefix", "posixpath.dirname", "posixpath.exists",
    "posixpath.expanduser", "posixpath.expandvars", "posixpath.getatime",
    "posixpath.getctime", "posixpath.getmtime", "posixpath.getsize",
    "posixpath.isabs", "posixpath.isdir", "posixpath.isfile",
    "posixpath.islink", "posixpath.ismount", "posixpath.join",
    "posixpath.lexists", "posixpath.normcase", "posixpath.normpath",
    "posixpath.realpath", "posixpath.relpath", "posixpath.samefile",
    "posixpath.split", "posixpath.splitext", "posixpath.splitroot",
    "os.path.abspath", "os.path.basename", "os.path.commonpath",
    "os.path.commonprefix", "os.path.dirname", "os.path.exists",
    "os.path.expanduser", "os.path.expandvars", "os.path.getatime",
    "os.path.getctime", "os.path.getmtime", "os.path.getsize",
    "os.path.isabs", "os.path.isdir", "os.path.isfile", "os.path.islink",
    "os.path.ismount", "os.path.join", "os.path.lexists", "os.path.normcase",
    "os.path.normpath", "os.path.realpath", "os.path.relpath",
    "os.path.samefile", "os.path.split", "os.path.splitext",
    "os.path.splitroot",
    # operator
    "operator.add", "operator.sub", "operator.mul", "operator.truediv",
    "operator.floordiv", "operator.mod", "operator.pow", "operator.neg",
    "operator.pos", "operator.abs", "operator.eq", "operator.ne",
    "operator.lt", "operator.le", "operator.gt", "operator.ge",
    "operator.not_", "operator.truth", "operator.and_", "operator.or_",
    "operator.xor", "operator.index", "operator.itemgetter",
    # os
    "os.getcwd", "os.listdir", "os.walk", "os.scandir", "os.stat",
    "os.lstat", "os.fspath", "os.getenv", "os.cpu_count",
    # os.environ
    "os.environ.get", "os.environ.keys", "os.environ.values",
    "os.environ.items", "os.environ.copy",
    # pathlib
    "pathlib.Path", "pathlib.PurePath", "pathlib.PurePosixPath",
    "pathlib.PureWindowsPath", "pathlib.Path.home", "pathlib.Path.cwd",
    "pathlib.PurePath.joinpath",
    # platform
    "platform.system", "platform.release", "platform.version",
    "platform.machine", "platform.platform", "platform.python_version",
    "platform.python_implementation", "platform.node",
    # pprint
    "pprint.pprint", "pprint.pformat",
    # re
    "re.compile", "re.search", "re.match", "re.fullmatch", "re.findall",
    "re.finditer", "re.split", "re.sub", "re.subn", "re.escape",
    # shlex
    "shlex.split", "shlex.join", "shlex.quote",
    # shutil
    "shutil.which", "shutil.get_terminal_size",
    # struct
    "struct.pack", "struct.unpack", "struct.unpack_from", "struct.calcsize",
    "struct.iter_unpack", "struct.Struct",
    # sys
    "sys.exit", "sys.getsizeof", "sys.getdefaultencoding",
    "sys.getfilesystemencoding", "sys.stdout.reconfigure",
    "sys.stderr.reconfigure",
    # textwrap
    "textwrap.wrap", "textwrap.fill", "textwrap.dedent", "textwrap.indent",
    "textwrap.shorten",
    # time
    "time.time", "time.time_ns", "time.monotonic", "time.monotonic_ns",
    "time.perf_counter", "time.perf_counter_ns", "time.gmtime",
    "time.localtime", "time.strftime", "time.strptime", "time.asctime",
    "time.ctime",
    # tomllib
    "tomllib.loads", "tomllib.load",
    # unicodedata
    "unicodedata.normalize", "unicodedata.name", "unicodedata.lookup",
    "unicodedata.category",
    # urllib.parse
    "urllib.parse.urlparse", "urllib.parse.urlsplit",
    "urllib.parse.urlunparse", "urllib.parse.urlunsplit",
    "urllib.parse.urljoin", "urllib.parse.parse_qs",
    "urllib.parse.parse_qsl", "urllib.parse.urlencode",
    "urllib.parse.quote", "urllib.parse.quote_plus", "urllib.parse.unquote",
    "urllib.parse.unquote_plus",
    # uuid
    "uuid.UUID", "uuid.uuid4", "uuid.uuid5", "uuid.uuid3",
    # xml.etree.ElementTree
    "xml.etree.ElementTree.fromstring", "xml.etree.ElementTree.parse",
    "xml.etree.ElementTree.tostring", "xml.etree.ElementTree.ElementTree",
    # zlib
    "zlib.decompress", "zlib.crc32", "zlib.adler32",
})

# ---------------------------------------------------------------------------
# Node whitelist (spec 3.5 Pass 2). Anything else fails closed.
# ---------------------------------------------------------------------------

_NODE_WHITELIST = set({
    "Module", "Expr", "Assign", "AnnAssign", "AugAssign", "Raise", "Pass",
    "Break", "Continue", "Return", "Assert", "If", "For", "While", "With",
    "withitem", "Try", "ExceptHandler", "FunctionDef", "Import", "ImportFrom",
    "Match", "match_case",
    "MatchValue", "MatchSingleton", "MatchSequence", "MatchMapping",
    "MatchClass", "MatchStar", "MatchAs", "MatchOr",
    "Constant", "Name", "Tuple", "List", "Set", "Dict", "BinOp", "UnaryOp",
    "BoolOp", "Compare", "IfExp", "Subscript", "Slice", "Attribute",
    "JoinedStr", "FormattedValue", "ListComp", "SetComp", "DictComp",
    "GeneratorExp", "comprehension", "Starred", "NamedExpr", "Lambda",
    "Yield", "YieldFrom", "Call", "arguments", "arg", "keyword", "alias",
})
for _n in dir(ast):
    _o = getattr(ast, _n)
    if isinstance(_o, type) and issubclass(_o, ast.AST):
        if (issubclass(_o, ast.operator) or issubclass(_o, ast.unaryop)
                or issubclass(_o, ast.cmpop) or issubclass(_o, ast.boolop)
                or issubclass(_o, ast.expr_context)):
            _NODE_WHITELIST.add(_n)

_DUNDER_OK = frozenset({"__name__", "__file__", "__version__", "__doc__"})

_STDLIB_NAMES = set(getattr(sys, "stdlib_module_names", set()))
_SHADOW_EXTS = (".py", ".pyw", ".pyc", ".pyd")


def _line(node):
    ln = getattr(node, "lineno", None)
    return ln if ln else 1


def _unsafe(reason, node):
    return {"parse_ok": True, "safe": False,
            "offense": "%s at line %d" % (reason, _line(node))}


# ---------------------------------------------------------------------------
# CWD stdlib-shadow scan (V2-M4)
# ---------------------------------------------------------------------------

def _scan_cwd_shadow(cwd):
    if not _STDLIB_NAMES:
        return None
    casefold = (os.name == "nt")
    stdlib_lower = {m.lower() for m in _STDLIB_NAMES} if casefold else _STDLIB_NAMES
    try:
        entries = list(os.scandir(cwd))
    except OSError:
        return None
    for entry in entries:
        try:
            is_dir = entry.is_dir()
        except OSError:
            continue
        nm = entry.name
        cmp_nm = nm.lower() if casefold else nm
        if is_dir:
            if cmp_nm not in stdlib_lower:
                continue
            try:
                inits = [e.name for e in os.scandir(entry.path)]
            except OSError:
                continue
            has_init = False
            for iname in inits:
                low = iname.lower()
                if low in ("__init__.py", "__init__.pyw", "__init__.pyc"):
                    has_init = True
                    break
                if low.startswith("__init__") and low.endswith(".pyd"):
                    has_init = True
                    break
            if has_init:
                return (nm, nm.split(".")[0])
        else:
            low = nm.lower()
            if not low.endswith(_SHADOW_EXTS):
                continue
            stem = nm.split(".")[0]
            cmp_stem = stem.lower() if casefold else stem
            if cmp_stem in stdlib_lower:
                return (nm, stem)
    return None


# ---------------------------------------------------------------------------
# Pass 1: flow-insensitive symbol & taint collection
# ---------------------------------------------------------------------------

class _Pass1(object):
    def __init__(self, allowed_modules):
        self.allowed = set(allowed_modules or [])
        self.symbol_origins = {}
        self.user_funcs = set()
        self.bound_counts = {}
        self.rhs_kinds = {}
        self.ambiguous = set()
        self.local_names = set()
        self.error = None

    def _bind(self, name, kind):
        self.bound_counts[name] = self.bound_counts.get(name, 0) + 1
        self.rhs_kinds.setdefault(name, []).append(kind)
        self.local_names.add(name)

    def _add_origin(self, name, origin):
        self.symbol_origins.setdefault(name, set()).add(origin)

    def run(self, tree):
        for node in ast.walk(tree):
            if self.error:
                return
            if isinstance(node, (ast.FunctionDef,)):
                if node.decorator_list:
                    self.error = _unsafe("decorated function definition", node)
                    return
                self.user_funcs.add(node.name)
                self._collect_params(node.args)
            elif isinstance(node, ast.Lambda):
                self._collect_params(node.args)
            elif isinstance(node, ast.Import):
                for alias in node.names:
                    if alias.name.split(".")[0] not in self.allowed and \
                            alias.name not in self.allowed:
                        self.error = _unsafe(
                            "import of module '%s' not in allowed_modules"
                            % alias.name, node)
                        return
                    if alias.asname:
                        self._add_origin(alias.asname, alias.name)
                        self._bind(alias.asname, "symbol_alias")
                    else:
                        root = alias.name.split(".")[0]
                        self._add_origin(root, root)
                        self._bind(root, "symbol_alias")
            elif isinstance(node, ast.ImportFrom):
                if node.level and node.level > 0:
                    self.error = _unsafe("relative import", node)
                    return
                if node.module is None:
                    self.error = _unsafe("invalid from-import", node)
                    return
                if node.module not in self.allowed:
                    self.error = _unsafe(
                        "import of module '%s' not in allowed_modules"
                        % node.module, node)
                    return
                for alias in node.names:
                    if alias.name == "*":
                        self.error = _unsafe("star import", node)
                        return
                    bound = alias.asname or alias.name
                    self._add_origin(bound, "%s.%s" % (node.module, alias.name))
                    self._bind(bound, "symbol_alias")
            elif isinstance(node, ast.Assign):
                kind = self._classify(node.value)
                for tgt in node.targets:
                    self._bind_target(tgt, kind, node.value)
            elif isinstance(node, ast.AnnAssign):
                kind = self._classify(node.value) if node.value else "other"
                self._bind_target(node.target, kind, node.value)
            elif isinstance(node, ast.AugAssign):
                self._bind_target(node.target, "other", node.value)
            elif isinstance(node, ast.NamedExpr):
                kind = self._classify(node.value)
                self._bind_target(node.target, kind, node.value)
            elif isinstance(node, ast.For):
                self._bind_target(node.target, "other", None)
            elif isinstance(node, ast.comprehension):
                self._bind_target(node.target, "other", None)
            elif isinstance(node, ast.withitem):
                if node.optional_vars is not None:
                    self._bind_target(node.optional_vars, "other", None)
            elif isinstance(node, ast.ExceptHandler):
                if node.name:
                    self._bind(node.name, "other")

    def _collect_params(self, args):
        for a in list(getattr(args, "posonlyargs", []) or []) + list(args.args) \
                + list(args.kwonlyargs):
            self.local_names.add(a.arg)
        if args.vararg:
            self.local_names.add(args.vararg.arg)
        if args.kwarg:
            self.local_names.add(args.kwarg.arg)

    def _is_container(self, value):
        if isinstance(value, (ast.Dict, ast.List, ast.Set, ast.comprehension,
                              ast.ListComp, ast.SetComp, ast.DictComp)):
            return True
        if isinstance(value, ast.GeneratorExp):
            return True
        if isinstance(value, ast.Call) and isinstance(value.func, ast.Name) \
                and value.func.id in ("set", "dict", "list", "tuple") \
                and not value.args and not value.keywords:
            return True
        return False

    def _resolve_symbol_ref(self, value):
        # Returns resolved dotted origin for a reference to an imported
        # module/symbol (Name in symbol_origins, or Attribute chain rooted at
        # one), else None.
        parts = []
        node = value
        while isinstance(node, ast.Attribute):
            parts.append(node.attr)
            node = node.value
        if isinstance(node, ast.Name) and node.id in self.symbol_origins:
            origins = self.symbol_origins[node.id]
            if len(origins) == 1:
                base = next(iter(origins))
                parts.reverse()
                return ".".join([base] + parts)
        return None

    def _classify(self, value):
        if value is None:
            return "other"
        if self._is_container(value):
            return "local_container"
        if isinstance(value, ast.Call) and isinstance(value.func, ast.Name) \
                and value.func.id == "type":
            return "type_call"
        if isinstance(value, ast.Name) and value.id in self.symbol_origins:
            return "symbol_alias"
        if isinstance(value, ast.Attribute):
            if self._resolve_symbol_ref(value) is not None:
                return "symbol_alias"
        return "other"

    def _bind_target(self, target, kind, value):
        for nm in self._target_names(target):
            self._bind(nm, kind)
            if kind == "symbol_alias":
                origin = None
                if isinstance(value, ast.Name) and value.id in self.symbol_origins:
                    origin = value.id
                    for o in self.symbol_origins[value.id]:
                        self._add_origin(nm, o)
                else:
                    resolved = self._resolve_symbol_ref(value)
                    if resolved is not None:
                        self._add_origin(nm, resolved)
            elif kind == "type_call":
                self.ambiguous.add(nm)

    def _target_names(self, target):
        names = []
        if isinstance(target, ast.Name):
            names.append(target.id)
        elif isinstance(target, (ast.Tuple, ast.List)):
            for e in target.elts:
                names.extend(self._target_names(e))
        elif isinstance(target, ast.Starred):
            names.extend(self._target_names(target.value))
        return names

    def finalize(self):
        # local_containers
        local_containers = set()
        for name, kinds in self.rhs_kinds.items():
            if not kinds:
                continue
            if all(k == "local_container" for k in kinds) \
                    and name not in self.symbol_origins \
                    and name not in self.ambiguous:
                local_containers.add(name)
        # multi-binding alias taint
        for name, origins in self.symbol_origins.items():
            kinds = self.rhs_kinds.get(name, [])
            has_non_alias = any(k != "symbol_alias" for k in kinds)
            if origins and (has_non_alias or len(origins) >= 2):
                self.ambiguous.add(name)
        return local_containers


# ---------------------------------------------------------------------------
# Pass 2: exhaustive validation
# ---------------------------------------------------------------------------

class _Checker(object):
    def __init__(self, tree, p1, local_containers, allowed_calls_extra,
                 denied_calls):
        self.tree = tree
        self.p1 = p1
        self.local_containers = local_containers
        self.extra = set(allowed_calls_extra or [])
        self.denied = {str(d).lower() for d in (denied_calls or [])}
        # Precompute: nodes that are part of a Call.func dotted chain.
        self.call_func_ids = set()
        self.attr_value_ids = set()
        self.attr_prefix_ids = set()
        self.type_name_call_ids = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Call):
                self._mark_func_chain(node.func)
            if isinstance(node, ast.Attribute):
                self.attr_value_ids.add(id(node.value))
                # Mark dotted-chain prefixes so intermediate nodes (os.path in
                # os.path.basename) are validated only as part of the full chain.
                cur = node.value
                while isinstance(cur, ast.Attribute):
                    self.attr_prefix_ids.add(id(cur))
                    cur = cur.value
                if node.attr == "__name__" and isinstance(node.ctx, ast.Load) \
                        and isinstance(node.value, ast.Call):
                    self.type_name_call_ids.add(id(node.value))

    def _mark_func_chain(self, func):
        node = func
        while isinstance(node, ast.Attribute):
            self.call_func_ids.add(id(node))
            node = node.value
        if isinstance(node, ast.Name):
            self.call_func_ids.add(id(node))

    def check(self):
        for node in ast.walk(self.tree):
            r = self._check_node(node)
            if r:
                return r
        return {"parse_ok": True, "safe": True}

    def _check_node(self, node):
        if type(node).__name__ not in _NODE_WHITELIST:
            return _unsafe("disallowed syntax node '%s'"
                           % type(node).__name__, node)
        if isinstance(node, ast.Attribute):
            if node.attr.startswith("__") and node.attr not in _DUNDER_OK:
                return _unsafe("dunder attribute '%s'" % node.attr, node)
        if isinstance(node, ast.MatchClass):
            for k in node.kwd_attrs:
                if k.startswith("__") and k not in _DUNDER_OK:
                    return _unsafe("dunder match attribute '%s'" % k, node)
        if isinstance(node, (ast.Assign, ast.AnnAssign, ast.AugAssign)):
            targets = node.targets if isinstance(node, ast.Assign) else [node.target]
            for t in targets:
                r = self._check_target(t)
                if r:
                    return r
        if isinstance(node, ast.Call):
            return self._check_call(node)
        if isinstance(node, ast.Name) and isinstance(node.ctx, ast.Load):
            if id(node) in self.call_func_ids:
                return None
            return self._check_name(node)
        if isinstance(node, ast.Attribute) and isinstance(node.ctx, ast.Load):
            if id(node) in self.call_func_ids:
                return None
            if id(node) in self.attr_prefix_ids:
                return None
            return self._check_attribute(node)
        return None

    # -- assignment target gate (V2-M6) -----------------------------------
    def _check_target(self, target):
        if isinstance(target, ast.Name):
            return None
        if isinstance(target, (ast.Tuple, ast.List)):
            for e in target.elts:
                r = self._check_target(e)
                if r:
                    return r
            return None
        if isinstance(target, ast.Starred):
            return self._check_target(target.value)
        if isinstance(target, ast.Subscript):
            if isinstance(target.value, ast.Name) \
                    and target.value.id in self.local_containers:
                return None
            return _unsafe("subscript assignment target", target)
        return _unsafe("assignment target '%s'" % type(target).__name__, target)

    # -- reference gate: Name (rule 1) ------------------------------------
    def _check_name(self, node):
        nid = node.id
        if nid in self.p1.ambiguous:
            return _unsafe("ambiguous tainted name '%s'" % nid, node)
        if nid in self.p1.local_names and nid not in self.p1.symbol_origins:
            return None
        if nid in self.p1.user_funcs:
            return None
        if nid in self.p1.symbol_origins:
            if id(node) in self.attr_value_ids:
                return None
            origins = self.p1.symbol_origins[nid]
            if len(origins) == 1 and next(iter(origins)) in SAFE_CLASS_CONSTRUCTORS:
                return None
            return _unsafe("module-rooted name '%s' used as value" % nid, node)
        if nid in SAFE_VALUE_BUILTINS:
            return None
        if nid in _BUILTIN_NAMES:
            return _unsafe("builtin '%s' not allowed as value" % nid, node)
        # Unknown free name: opaque data value (not module-rooted, not
        # tainted). The reference gate only restricts module/symbol names.
        return None

    # -- reference gate: Attribute (rules 2/3) ----------------------------
    def _check_attribute(self, node):
        root, attrs = self._chain(node)
        if root is not None and root in self.p1.symbol_origins:
            if root in self.p1.ambiguous:
                return _unsafe("ambiguous tainted name '%s'" % root, node)
            origins = self.p1.symbol_origins[root]
            if len(origins) != 1:
                return _unsafe("ambiguous module origin for '%s'" % root, node)
            base = next(iter(origins))
            full = ".".join([base] + attrs)
            # module-data longest-prefix rule (F11)
            for k in range(len(attrs), 0, -1):
                prefix = ".".join([base] + attrs[:k])
                if prefix in DATA_ATTR_ALLOWLIST:
                    for a in attrs[k:]:
                        if a not in SAFE_DATA_ATTR_NAMES \
                                and a not in PURE_BOUND_STR_METHODS:
                            return _unsafe("attribute '%s' not allowed as value"
                                           % a, node)
                    return None
            if full in DATA_ATTR_ALLOWLIST or full in PURE_FIRSTCLASS_CALLABLES:
                return None
            return _unsafe("module attribute '%s' not allowed as value"
                           % full, node)
        # rule 3: instance / call-result / data-prefix attribute value
        attr = node.attr
        if attr in SAFE_DATA_ATTR_NAMES or attr in PURE_BOUND_STR_METHODS:
            return None
        return _unsafe("bound method or unallowlisted attribute '.%s' used as value"
                       % attr, node)

    def _chain(self, node):
        attrs = []
        cur = node
        while isinstance(cur, ast.Attribute):
            attrs.append(cur.attr)
            cur = cur.value
        if isinstance(cur, ast.Name):
            attrs.reverse()
            return cur.id, attrs
        return None, None

    # -- call gate --------------------------------------------------------
    def _check_call(self, node):
        func = node.func
        if not isinstance(func, (ast.Name, ast.Attribute)):
            return _unsafe("call target must be a name or attribute", node)
        # denied check
        dotted = self._dotted(func)
        if dotted is not None and dotted.lower() in self.denied:
            return _unsafe("denied call '%s'" % dotted, node)

        if isinstance(func, ast.Name):
            return self._check_name_call(node, func)
        return self._check_attr_call(node, func)

    def _dotted(self, func):
        root, attrs = self._chain(func)
        if root is None:
            return None
        return ".".join([root] + attrs)

    def _has_star(self, node):
        for a in node.args:
            if isinstance(a, ast.Starred):
                return True
        for k in node.keywords:
            if k.arg is None:
                return True
        return False

    def _check_name_call(self, node, func):
        nid = func.id
        if nid in self.p1.ambiguous:
            return _unsafe("ambiguous tainted call '%s'" % nid, node)
        if nid in self.p1.user_funcs:
            return None
        if nid in self.p1.symbol_origins:
            origins = self.p1.symbol_origins[nid]
            if len(origins) != 1:
                return _unsafe("ambiguous origin for '%s'" % nid, node)
            key = next(iter(origins))
            return self._check_qualified(node, key, [])
        if nid == "open":
            return self._check_open(node, mode_index=1, receiver=None)
        if nid == "type":
            if len(node.args) == 1 and not node.keywords \
                    and not self._has_star(node) \
                    and id(node) in self.type_name_call_ids:
                return None
            return _unsafe("type() call only allowed as type(x).__name__", node)
        if nid in SAFE_VALUE_BUILTINS or nid in EXTRA_CALL_BUILTINS:
            if nid == "iter" and len(node.args) != 1:
                return _unsafe("iter() requires exactly one argument", node)
            return None
        return _unsafe("call to '%s' not allowed" % nid, node)

    def _check_attr_call(self, node, func):
        root, attrs = self._chain(func)
        if root is not None and root in self.p1.symbol_origins:
            if root in self.p1.ambiguous:
                return _unsafe("ambiguous tainted call on '%s'" % root, node)
            origins = self.p1.symbol_origins[root]
            if len(origins) != 1:
                return _unsafe("ambiguous origin for '%s'" % root, node)
            base = next(iter(origins))
            return self._check_qualified(node, base, attrs)
        # instance method gate
        return self._check_instance_call(node, func)

    def _check_qualified(self, node, base, attrs):
        full = ".".join([base] + attrs)
        if full in self.extra or full in QUALIFIED_CALL_ALLOWLIST:
            return None
        # module-data prefix delegation (F11)
        for k in range(1, len(attrs)):
            prefix = ".".join([base] + attrs[:k])
            if prefix in DATA_ATTR_ALLOWLIST:
                for a in attrs[k:-1]:
                    if a not in SAFE_DATA_ATTR_NAMES:
                        return _unsafe("attribute '%s' not allowed" % a, node)
                method = attrs[-1]
                return self._instance_method(node, method, node.func.value)
        return _unsafe("qualified call '%s' not in allowlist" % full, node)

    def _check_instance_call(self, node, func):
        receiver = func.value
        # receiver guard
        for sub in ast.walk(receiver):
            if isinstance(sub, ast.Call) and isinstance(sub.func, ast.Name) \
                    and sub.func.id == "type":
                return _unsafe("type() result used as call receiver", node)
            if isinstance(sub, ast.Attribute):
                r, a = self._chain(sub)
                if r == "sys" and a == ["modules"]:
                    return _unsafe("sys.modules used as call receiver", node)
        return self._instance_method(node, func.attr, receiver)

    def _instance_method(self, node, method, receiver):
        if method == "copy":
            if len(node.args) == 0 and not node.keywords \
                    and not self._has_star(node):
                return None
            return _unsafe(".copy() must have no arguments", node)
        if method == "replace":
            if 2 <= len(node.args) <= 3 and not node.keywords \
                    and not self._has_star(node):
                return None
            return _unsafe(".replace() requires 2-3 positional arguments", node)
        if method == "open":
            return self._check_open(node, mode_index=0, receiver=receiver)
        if method in LOCAL_CONTAINER_MUTATORS:
            if isinstance(receiver, ast.Name) \
                    and receiver.id in self.local_containers:
                return None
            return _unsafe(".%s() only allowed on local containers" % method, node)
        if method in SAFE_INSTANCE_METHODS:
            return None
        return _unsafe("instance method '.%s' not allowed" % method, node)

    def _check_open(self, node, mode_index, receiver):
        if self._has_star(node):
            return _unsafe("open() with *args/**kwargs", node)
        allowed_kw = {"mode", "encoding", "errors", "newline"}
        for k in node.keywords:
            if k.arg not in allowed_kw:
                return _unsafe("open() keyword '%s' not allowed" % k.arg, node)
        mode = "r"
        if len(node.args) > mode_index:
            mode = self._const_str(node.args[mode_index])
        for k in node.keywords:
            if k.arg == "mode":
                mode = self._const_str(k.value)
        if mode not in ("r", "rt", "rb"):
            return _unsafe("open() mode '%s' not read-only" % mode, node)
        return None

    def _const_str(self, node):
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            return node.value
        return None


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def check_source(code, cwd="", allowed_modules=None, allowed_calls_extra=None,
                 denied_calls=None):
    try:
        tree = ast.parse(code)
    except SyntaxError as e:
        return {"parse_ok": False, "safe": False,
                "offense": "SyntaxError at line %d" % (e.lineno or 1)}
    except Exception as e:
        return {"parse_ok": False, "safe": False,
                "offense": "SyntaxError at line %d" % (getattr(e, "lineno", 1) or 1)}

    if cwd:
        has_import = any(isinstance(n, (ast.Import, ast.ImportFrom))
                         for n in ast.walk(tree))
        if has_import:
            hit = _scan_cwd_shadow(cwd)
            if hit:
                return {"parse_ok": True, "safe": False,
                        "offense": ("working directory file '%s' shadows stdlib "
                                    "module '%s' at line 1" % (hit[0], hit[1]))}

    p1 = _Pass1(allowed_modules)
    p1.run(tree)
    if p1.error:
        return p1.error
    local_containers = p1.finalize()

    checker = _Checker(tree, p1, local_containers, allowed_calls_extra,
                       denied_calls)
    return checker.check()


def main():
    data = json.loads(sys.stdin.read())
    result = check_source(
        data.get("code", ""),
        cwd=data.get("cwd", "") or "",
        allowed_modules=data.get("allowed_modules") or [],
        allowed_calls_extra=data.get("allowed_calls_extra") or [],
        denied_calls=data.get("denied_calls") or [],
    )
    sys.stdout.write(json.dumps(result, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
