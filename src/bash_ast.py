#!/usr/bin/env python3
"""Newline-delimited JSON bash syntax sidecar (protocol 1).

The process only parses text. It never executes commands, expands variables,
reads input files, or accesses the network.
"""
import json
import re
import sys

try:
    from tree_sitter import Language, Parser
    import tree_sitter_bash
    PARSER = Parser()
    PARSER.language = Language(tree_sitter_bash.language())
    VERSIONS = {"tree_sitter": "0.25.2", "tree_sitter_bash": "0.25.1"}
except Exception:
    PARSER = None
    VERSIONS = {"tree_sitter": "0.25.2", "tree_sitter_bash": "0.25.1"}

MAX_TEXT_BYTES = 65536
DECLARATIONS = {"export", "declare", "local", "readonly", "typeset", "unset"}


def text(node, source):
    if isinstance(source, bytes):
        return source[node.start_byte:node.end_byte].decode("utf-8", "replace")
    encoded = source.encode("utf-8")
    return encoded[node.start_byte:node.end_byte].decode("utf-8", "replace")


def children(node, kind=None):
    return [c for c in node.children if kind is None or c.type == kind]


def descendants(node, kind):
    result = []
    for child in node.children:
        if child.type == kind:
            result.append(child)
        result.extend(descendants(child, kind))
    return result


def decode_ansi_c(raw):
    """Decode the contents of $'...', rejecting values bash cannot pass."""
    out = []
    i = 0
    simple = {"a": 7, "b": 8, "e": 27, "E": 27, "f": 12, "n": 10,
              "r": 13, "t": 9, "v": 11, "\\": 92, "'": 39, '"': 34, "?": 127}
    while i < len(raw):
        if raw[i] != "\\":
            out.append(raw[i])
            i += 1
            continue
        i += 1
        if i >= len(raw):
            out.append("\\")
            break
        c = raw[i]
        i += 1
        if c in simple:
            out.append(chr(simple[c]))
        elif c in "01234567":
            digits = c
            while i < len(raw) and len(digits) < 3 and raw[i] in "01234567":
                digits += raw[i]
                i += 1
            out.append(chr(int(digits, 8)))
        elif c == "x":
            digits = raw[i:i + 2]
            if re.fullmatch(r"[0-9A-Fa-f]{1,2}", digits):
                out.append(chr(int(digits, 16)))
                i += len(digits)
            else:
                out.append("x")
        elif c in ("u", "U"):
            count = 4 if c == "u" else 8
            digits = raw[i:i + count]
            if not re.fullmatch(r"[0-9A-Fa-f]{%d}" % count, digits):
                raise ValueError("invalid ANSI-C code point")
            value = int(digits, 16)
            if value == 0 or value > 0x10FFFF or 0xD800 <= value <= 0xDFFF:
                raise ValueError("invalid ANSI-C code point")
            out.append(chr(value))
            i += count
        elif c == "C" and i < len(raw) and raw[i] == "-":
            i += 1
            if i >= len(raw):
                raise ValueError("invalid ANSI-C control escape")
            out.append(chr(ord(raw[i].upper()) & 31))
            i += 1
        elif c == "M" and i < len(raw) and raw[i] == "-":
            i += 1
            if i >= len(raw):
                raise ValueError("invalid ANSI-C meta escape")
            out.append(chr(ord(raw[i]) | 128))
            i += 1
        else:
            out.append(c)
    value = "".join(out)
    if "\x00" in value or any(0xD800 <= ord(c) <= 0xDFFF or ord(c) > 0x10FFFF for c in value):
        raise ValueError("invalid ANSI-C code point")
    return value


def word_info(node, source):
    raw = text(node, source)
    if node.type == "concatenation" and node.named_child_count:
        parts = [word_info(c, source) for c in node.children if c.is_named]
        return {"value": "".join(p["value"] for p in parts),
                "static": all(p["static"] for p in parts),
                "glob": any(p["glob"] for p in parts),
                "indirect": any(p["indirect"] for p in parts),
                "invalid": any(p["invalid"] for p in parts)}
    if node.type == "command_name" and node.named_child_count:
        first = node.named_children[0]
        if first.type == "concatenation":
            return word_info(first, source)
        raw = text(first, source)
    value = raw
    static = True
    glob = False
    indirect = False
    try:
        if raw.startswith("$'") and raw.endswith("'"):
            value = decode_ansi_c(raw[2:-1])
        elif raw.startswith("'") and raw.endswith("'"):
            value = raw[1:-1]
        elif raw.startswith('"') and raw.endswith('"'):
            inner = raw[1:-1]
            value = re.sub(r"\\([\\\"$`])", r"\1", inner).replace("\\\n", "")
        else:
            value = re.sub(r"\\\n", "", raw)
            value = re.sub(r"\\(.)", r"\1", value)
    except ValueError:
        return {"value": "\ufffd", "static": False, "glob": True,
                "indirect": False, "invalid": True}
    quoted_literal = raw.startswith("'") and raw.endswith("'")
    if re.search(r"\$(?:\{|\(|[A-Za-z_0-9!?*#@])|`", raw) and not quoted_literal:
        static = False
    if re.search(r"\$\{![A-Za-z_][A-Za-z0-9_]*\}", raw):
        indirect = not quoted_literal
    if re.search(r"[*?\[\]{}]", raw) and not quoted_literal:
        glob = True
    return {"value": value, "static": static, "glob": glob,
            "indirect": indirect, "invalid": False}


def canonical_word(value):
    if re.fullmatch(r"[A-Za-z0-9_@%+=:,./-]+", value):
        return value
    return "'" + value.replace("'", "'\\''") + "'"


def operand(node, source):
    kind = node.type
    raw = text(node, source)
    if kind in ("number",):
        return {"type": "number", "value": raw}
    if kind in ("variable_name", "word", "command_name"):
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", raw):
            return {"type": "name", "value": raw}
        return {"type": "other", "value": raw}
    if kind in ("simple_expansion", "expansion"):
        inner = descendants(node, "variable_name")
        if inner:
            return {"type": "name", "value": text(inner[0], source)}
        return {"type": "indirect", "value": raw}
    if kind in ("string", "string_content", "raw_string", "ansi_c_string"):
        return {"type": "string", "value": raw}
    if kind in ("command_substitution", "process_substitution", "arithmetic_expansion"):
        return {"type": "substitution", "value": raw}
    if kind in ("special_variable",):
        return {"type": "special", "value": raw}
    return {"type": "other", "value": raw}


def arithmetic_operands(node, source):
    result = []
    for child in node.children:
        if child.type in ("(", ")", "((", "))", ";", "+", "-", "*", "/", "%", "<", ">", "=", "++", "--", "!", "&", "|", "^", "~", "?", ":", ","):
            continue
        if child.type in ("number", "variable_name", "word", "command_name", "simple_expansion", "expansion", "string", "string_content", "raw_string", "ansi_c_string", "command_substitution", "process_substitution", "arithmetic_expansion", "binary_expression", "unary_expression", "postfix_expression", "prefix_expression", "assignment", "variable_assignment"):
            if child.type in ("binary_expression", "unary_expression", "postfix_expression", "prefix_expression", "assignment", "variable_assignment"):
                result.extend(arithmetic_operands(child, source))
            else:
                result.append(operand(child, source))
        elif child.named_child_count:
            result.extend(arithmetic_operands(child, source))
    return result


def redirect_info(node, source):
    raw = text(node, source)
    op = next((c for c in node.children if not c.is_named), None)
    operator = text(op, source) if op else raw.split()[0]
    destination = next((c for c in node.children if c.is_named and c.type not in ("file_descriptor", "heredoc_start", "heredoc_body", "heredoc_end")), None)
    if node.type == "heredoc_redirect":
        start = next((c for c in node.children if c.type == "heredoc_start"), None)
        body = next((c for c in node.children if c.type == "heredoc_body"), None)
        quoted = bool(start and (text(start, source).startswith("'") or text(start, source).startswith('"') or text(start, source).startswith("\\")))
        body_text = text(body, source) if body else ""
        return {"op": operator, "fd": None, "target": text(start, source) if start else "",
                "line": node.start_point.row + 1, "target_static": True,
                "kind": "heredoc", "quoted": quoted, "text": body_text,
                "static": quoted}
    if node.type == "herestring_redirect":
        info = word_info(destination, source) if destination else {"value": "", "static": False}
        return {"op": operator, "fd": None, "target": info["value"], "line": node.start_point.row + 1,
                "target_static": info["static"], "kind": "herestring", "text": info["value"],
                "static": info["static"]}
    if operator in ("<", "0<"):
        kind = "read"
    elif operator in ("<>",):
        kind = "readwrite"
    elif operator in ("<&", ">&"):
        kind = "dup"
    elif operator == ">>":
        kind = "append"
    else:
        kind = "write"
    info = word_info(destination, source) if destination else {"value": "", "static": False, "glob": False}
    fd_node = next((c for c in node.children if c.type == "file_descriptor"), None)
    fd = int(text(fd_node, source)) if fd_node else None
    return {"op": operator, "fd": fd, "target": info["value"], "line": node.start_point.row + 1,
            "target_static": info["static"] and not info["glob"], "kind": kind}


def assignment_info(node, source, via=None):
    name_node = next((c for c in node.children if c.type in ("variable_name", "subscript")), None)
    if not name_node:
        return None
    raw_name = text(name_node, source)
    name = raw_name.split("[", 1)[0]
    value_node = next((c for c in node.children if c.type not in ("variable_name", "subscript", "=", "+=")), None)
    value = text(value_node, source) if value_node else ""
    info = word_info(value_node, source) if value_node else {"value": "", "static": True}
    result = {"name": name, "value": info["value"], "static": info["static"]}
    if "[" in raw_name:
        result["subscript"] = True
    if via:
        result["via"] = via
    return result


def default_expansions(node, source):
    result = []
    raw = text(node, source)
    for match in re.finditer(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?:\[([^]]+)\])?(:?=[^}]*)\}", raw):
        name = match.group(1)
        expression = match.group(3)
        value = expression[2:] if expression.startswith(":=") else expression[1:]
        info = word_info(type("Word", (), {"start_byte": 0, "end_byte": len(value)})(), value.encode()) if False else None
        static = not re.search(r"[$`]", value)
        result.append({"name": name, "value": value.strip("'\""), "static": static,
                       "via": "default_expansion", "subscript": bool(match.group(2))})
    return result


def make_invocation(node, source, kind, context, ident, parent=None, scope=None):
    argv_nodes = []
    assignments = []
    redirects = []
    stdin = []
    arith = []
    test_names = []
    head = ""
    head_static = True
    if kind == "command":
        name_node = next((c for c in node.children if c.type == "command_name"), None)
        if name_node:
            argv_nodes.append(name_node)
            head_info = word_info(name_node, source)
            head = head_info["value"]
            head_static = head_info["static"]
        for child in node.children:
            if child.type == "command_name":
                continue
            if child.type == "variable_assignment":
                assignments.append(assignment_info(child, source))
            elif child.type in ("word", "number", "raw_string", "string", "simple_expansion", "expansion", "command_substitution", "process_substitution", "arithmetic_expansion", "ansi_c_string", "concatenation"):
                argv_nodes.append(child)
            elif child.type in ("file_redirect", "heredoc_redirect", "herestring_redirect"):
                redirects.append(redirect_info(child, source))
        redirect_parent = node.parent
        while redirect_parent and redirect_parent.type in ("list", "pipeline"):
            command_children = [c for c in redirect_parent.children if c.type == "command"]
            if not command_children or command_children[-1] != node:
                redirect_parent = None
                break
            redirect_parent = redirect_parent.parent
        if redirect_parent and redirect_parent.type == "redirected_statement":
            for redirect_node in redirect_parent.children:
                if redirect_node.type in ("file_redirect", "heredoc_redirect", "herestring_redirect"):
                    redirects.append(redirect_info(redirect_node, source))
        elif node.parent and node.parent.type in ("file_redirect", "heredoc_redirect", "herestring_redirect"):
            redirects.append(redirect_info(node.parent, source))
    elif kind == "declaration":
        head_node = next((c for c in node.children if c.type in DECLARATIONS), None)
        head = text(head_node, source) if head_node else ""
        head_static = True
        argv_nodes = [c for c in node.children if c.type not in DECLARATIONS and c.type != "="]
        for child in node.children:
            if child.type == "variable_assignment":
                assignments.append(assignment_info(child, source))
        redirect_parent = node.parent
        while redirect_parent and redirect_parent.type in ("list", "pipeline"):
            command_children = [c for c in redirect_parent.children if c.type == "command"]
            if not command_children or command_children[-1] != node:
                redirect_parent = None
                break
            redirect_parent = redirect_parent.parent
        if redirect_parent and redirect_parent.type == "redirected_statement":
            for redirect_node in redirect_parent.children:
                if redirect_node.type in ("file_redirect", "heredoc_redirect", "herestring_redirect"):
                    redirects.append(redirect_info(redirect_node, source))
    elif kind == "assignment":
        assignments.append(assignment_info(node, source))
        if node.parent and node.parent.type in ("file_redirect", "heredoc_redirect", "herestring_redirect"):
            redirects.append(redirect_info(node.parent, source))
    elif kind == "test":
        head = "[[" if any(c.type == "[[" for c in node.children) else "["
        head_static = True
        argv_nodes = [c for c in node.children if c.type in ("[", "[[", "]", "]]")]
        for child in node.children:
            if child.type == "binary_expression":
                arith.append({"kind": "test_arith", "operands": arithmetic_operands(child, source)})
        redirect_parent = node.parent
        while redirect_parent and redirect_parent.type in ("list", "pipeline"):
            command_children = [c for c in redirect_parent.children if c.type == "command"]
            if not command_children or command_children[-1] != node:
                redirect_parent = None
                break
            redirect_parent = redirect_parent.parent
        if redirect_parent and redirect_parent.type == "redirected_statement":
            for redirect_node in redirect_parent.children:
                if redirect_node.type in ("file_redirect", "heredoc_redirect", "herestring_redirect"):
                    redirects.append(redirect_info(redirect_node, source))
        raw = text(node, source)
        for unary in descendants(node, "unary_expression"):
            operator_node = next((c for c in unary.children if c.type == "test_operator"), None)
            if not operator_node or text(operator_node, source) not in ("-v", "-R"):
                continue
            operator = text(operator_node, source)
            value_node = next((c for c in unary.children if c.type not in ("test_operator",)), None)
            if value_node:
                info = word_info(value_node, source)
                value = info["value"]
                static = info["static"] and value_node.type != "binary_expression"
            else:
                value = ""
                static = False
            test_names.append({"op": operator, "value": value, "static": static})
        if not test_names:
            for match in re.finditer(r"(?<!\S)(-v|-R)(?:\s+('(?:[^']*)'|\"[^\"]*\"|\S+))?", raw):
                value = match.group(2) or ""
                if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
                    value = value[1:-1]
                test_names.append({"op": match.group(1), "value": value,
                                   "static": bool(value) and not re.search(r"[$`]", value) and " " not in value})
    elif kind == "arith":
        head = "(("
        head_static = True
        arith.append({"kind": "for (( ))" if node.type == "c_style_for_statement" else "(( ))",
                      "operands": arithmetic_operands(node, source)})
    elif kind == "bare_redirect":
        head = ""
        head_static = True
    argv = [word_info(n, source)["value"] for n in argv_nodes]
    static = [word_info(n, source)["static"] for n in argv_nodes]
    glob = [word_info(n, source)["glob"] for n in argv_nodes]
    indirect = [word_info(n, source)["indirect"] for n in argv_nodes]
    for child in node.children:
        if child.type in ("arithmetic_expansion",):
            arith.append({"kind": "$(( ))", "operands": arithmetic_operands(child, source)})
        elif child.type in ("expansion", "simple_expansion"):
            raw = text(child, source)
            sub = re.search(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\[([^]]+)\]\}", raw)
            if sub:
                arith.append({"kind": "subscript", "operands": [{"type": "name", "value": sub.group(2)}]})
            sub = re.search(r"\$\{([A-Za-z_][A-Za-z0-9_]*):(-?)([0-9]+):([A-Za-z_][A-Za-z0-9_]*)\}", raw)
            if sub:
                arith.append({"kind": "substring", "operands": [{"type": "number", "value": sub.group(3)}, {"type": "name", "value": sub.group(4)}]})
        elif child.type == "string":
            for expansion in descendants(child, "expansion"):
                raw = text(expansion, source)
                sub = re.search(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\[([^]]+)\]\}", raw)
                if sub:
                    arith.append({"kind": "subscript", "operands": [{"type": "name", "value": sub.group(2)}]})
                sub = re.search(r"\$\{([A-Za-z_][A-Za-z0-9_]*):(-?)([0-9]+):([A-Za-z_][A-Za-z0-9_]*)\}", raw)
                if sub:
                    arith.append({"kind": "substring", "operands": [{"type": "number", "value": sub.group(3)}, {"type": "name", "value": sub.group(4)}]})
    assignments.extend(default_expansions(node, source))
    for item in stdin:
        pass
    for redirect in redirects:
        if redirect["kind"] == "heredoc":
            stdin.append({"kind": "heredoc", "quoted": redirect["quoted"], "text": redirect["text"], "static": redirect["static"]})
        elif redirect["kind"] == "herestring":
            stdin.append({"kind": "herestring", "text": redirect["text"], "static": redirect["static"]})
        elif redirect["kind"] == "read":
            stdin.append({"kind": "file", "path": redirect["target"], "static": redirect["target_static"]})
    canonical = " ".join(canonical_word(v) for v in argv)
    return {"id": ident, "parent": parent, "kind": kind, "line": node.start_point.row + 1,
            "argv": argv, "argv_static": static, "argv_glob": glob, "argv_indirect": indirect,
            "head": head, "head_static": head_static, "canonical": canonical,
            "assignments": [a for a in assignments if a], "redirects": redirects,
            "stdin": stdin, "context": context, "pipeline": None, "operator_before": None,
            "span": [node.start_byte, node.end_byte], "arith": arith, "test_names": test_names,
            "scope": scope}


def loop_assignments(node, source):
    result = []
    if node.type not in ("for_statement", "select_statement"):
        return result
    name_node = next((c for c in node.children if c.type == "variable_name"), None)
    if not name_node:
        return result
    name = text(name_node, source)
    in_node = next((c for c in node.children if c.type == "in"), None)
    if not in_node:
        return result
    words = []
    seen_in = False
    for child in node.children:
        if child == in_node:
            seen_in = True
            continue
        if not seen_in or child.type == "do_group":
            continue
        if child.type in ("word", "number", "raw_string", "string", "ansi_c_string", "concatenation", "simple_expansion", "expansion"):
            words.append(child)
    if not words:
        return result
    infos = [word_info(word, source) for word in words]
    numeric = all(re.fullmatch(r"-?[0-9]+", info["value"]) for info in infos if info["static"])
    brace_range = any(re.fullmatch(r"\{[0-9]+\.\.[0-9]+\}", info["value"]) for info in infos if info["static"])
    result.append({
        "name": name,
        "values": [info["value"] for info in infos],
        "static": all(info["static"] for info in infos),
        "numeric": numeric or brace_range,
        "via": "for_loop",
    })
    return result


def walk(node, source, context, invocations, functions, errors, parent=None, function_bodies=None, loop_writes=None, scope=None):
    kind = None
    if node.type == "command":
        kind = "command"
    elif node.type == "declaration_command":
        kind = "declaration"
    elif node.type == "variable_assignment" and (not node.parent or node.parent.type != "command"):
        kind = "assignment"
    elif node.type == "test_command":
        kind = "test"
    elif node.type == "compound_statement" and node.children and node.children[0].type == "((":
        kind = "arith"
    elif node.type == "c_style_for_statement":
        kind = "arith"
    if kind:
        inv = make_invocation(node, source, kind, context, len(invocations), parent, scope)
        invocations.append(inv)
        current_parent = len(invocations) - 1
    else:
        current_parent = parent
    if loop_writes is not None and node.type in ("for_statement", "select_statement"):
        for lw in loop_assignments(node, source):
            lw["span"] = [node.start_byte, node.end_byte]
            loop_writes.append(lw)
    if node.type == "function_definition":
        name_node = next((c for c in node.children if c.type == "word"), None)
        if name_node:
            functions.append(text(name_node, source))
        context = context + ["function:" + functions[-1]] if functions else context
    elif node.type == "command_substitution":
        context = context + ["command_substitution"]
        scope = [node.start_byte, node.end_byte]
    elif node.type == "process_substitution":
        context = context + ["process_substitution"]
        scope = [node.start_byte, node.end_byte]
    elif node.type in ("if_statement", "elif_clause", "else_clause"):
        context = context + ["if"]
    elif node.type in ("while_statement", "for_statement", "c_style_for_statement", "do_group"):
        context = context + ["loop"]
    elif node.type in ("case_statement", "case_item"):
        context = context + ["case"]
    elif node.type in ("compound_statement", "subshell"):
        context = context + ["group"]
        if node.type == "subshell":
            scope = [node.start_byte, node.end_byte]
    elif node.type == "pipeline":
        context = context + ["pipeline stage"]
    for child in node.children:
        walk(child, source, context, invocations, functions, errors, current_parent, function_bodies, loop_writes, scope)
    if node.type in ("function_definition", "compound_statement", "case_statement"):
        redirects = [c for c in node.children if c.type in ("file_redirect", "heredoc_redirect", "herestring_redirect")]
        if redirects:
            inv = make_invocation(node, source, "bare_redirect", context, len(invocations), parent)
            inv["redirects"] = [redirect_info(r, source) for r in redirects]
            invocations.append(inv)


def parse_text(request):
    request_id = request.get("id")
    answer = {"id": request_id, "ok": True, "errors": [], "functions": [], "invocations": []}
    try:
        value = request.get("text", "")
        if not isinstance(value, str):
            raise ValueError("text must be a string")
        if len(value.encode("utf-8")) > MAX_TEXT_BYTES:
            answer["ok"] = False
            answer["errors"].append({"kind": "too_large", "line": 1})
            return answer
        if PARSER is None:
            raise RuntimeError("tree-sitter is unavailable")
        if re.search(r"<<-?\s*([A-Za-z_][A-Za-z0-9_]*)[^\n]*<<-?\s*[A-Za-z_]", value):
            answer["ok"] = False
            answer["errors"].append({"kind": "error", "line": 1})
            return answer
        parse_value = value.replace("\\\n", "")
        tree = PARSER.parse(parse_value.encode("utf-8"))
        if tree.root_node.has_error:
            answer["ok"] = False
            answer["errors"].append({"kind": "error", "line": tree.root_node.start_point.row + 1})
            return answer
        for node in descendants(tree.root_node, "heredoc_body"):
            parent = node.parent
            quoted = False
            if parent:
                start = next((c for c in parent.children if c.type == "heredoc_start"), None)
                if start:
                    raw = text(start, value)
                    quoted = raw.startswith("'") or raw.startswith('"') or raw.startswith("\\")
            body = text(node, value)
            if not quoted and "`" in body:
                answer["ok"] = False
                answer["errors"].append({"kind": "grammar_gap", "line": node.start_point.row + 1, "gap": "G1"})
            if not quoted and re.search(r"\$\(\(.*?\$\(", body, re.S):
                # G4 is fail-closed only when the resulting head is not static;
                # the walker still reports the inner command.
                pass
        for node in descendants(tree.root_node, "raw_string"):
            raw = text(node, value)
            if ("$" in raw or "`" in raw) and re.search(r"\$\{[^}]+:-?[^}]*'[^']*'", value):
                answer["ok"] = False
                answer["errors"].append({"kind": "grammar_gap", "line": node.start_point.row + 1, "gap": "G6"})
        if re.search(r'"\$\{[^}]+:-?[^}]*\$[({][^}]*\}"', value):
            answer["ok"] = False
            answer["errors"].append({"kind": "grammar_gap", "line": value[:value.find('${')].count("\n") + 1, "gap": "G6"})
        for node in descendants(tree.root_node, "ansi_c_string"):
            raw = text(node, value)
            try:
                decode_ansi_c(raw[2:-1] if raw.startswith("$'") else raw)
            except ValueError:
                answer["ok"] = False
                answer["errors"].append({"kind": "grammar_gap", "line": node.start_point.row + 1, "gap": "G5"})
        for match in re.finditer(r"\$'((?:\\.|[^'])*)'", value, re.S):
            try:
                decode_ansi_c(match.group(1))
            except ValueError:
                answer["ok"] = False
                answer["errors"].append({"kind": "grammar_gap", "line": value[:match.start()].count("\n") + 1, "gap": "G5"})
        if not answer["ok"]:
            return answer
        loop_writes = []
        walk(tree.root_node, parse_value, [], answer["invocations"], answer["functions"], answer["errors"], None, None, loop_writes)
        answer["loop_writes"] = loop_writes
        # A redirected compound with no command of its own still owns its redirect.
        for node in descendants(tree.root_node, "redirected_statement"):
            body = next((c for c in node.children if c.type not in ("file_redirect", "heredoc_redirect", "herestring_redirect")), None)
            redirect_nodes = [c for c in node.children if c.type in ("file_redirect", "heredoc_redirect", "herestring_redirect")]
            if (body is None and redirect_nodes) or (body and body.type in ("compound_statement", "case_statement")):
                if not any(i["kind"] == "bare_redirect" and i["span"] == [node.start_byte, node.end_byte] for i in answer["invocations"]):
                    inv = make_invocation(node, parse_value, "bare_redirect", [], len(answer["invocations"]))
                    inv["redirects"] = [redirect_info(c, parse_value) for c in redirect_nodes]
                    answer["invocations"].append(inv)
        return answer
    except Exception as exc:
        answer["ok"] = False
        answer["errors"].append({"kind": "helper_exception", "line": 1, "message": str(exc)[:300]})
        return answer


def main():
    for line in sys.stdin.buffer:
        try:
            request = json.loads(line.decode("utf-8"))
            if not isinstance(request, dict):
                raise ValueError("request must be an object")
            if request.get("op") == "hello":
                answer = {"ok": True, "protocol": 1, "versions": VERSIONS}
            else:
                answer = parse_text(request)
        except Exception as exc:
            answer = {"ok": False, "errors": [{"kind": "helper_exception", "line": 1, "message": str(exc)[:300]}]}
        try:
            output = json.dumps(answer, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        except Exception:
            output = json.dumps(answer, ensure_ascii=True, separators=(",", ":")).encode("ascii")
        sys.stdout.buffer.write(output + b"\n")
        sys.stdout.buffer.flush()


if __name__ == "__main__":
    main()
