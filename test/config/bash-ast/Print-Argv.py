#!/usr/bin/env python3
"""Argument printer used by Capture-NativeArgv.ps1.

Prints the exact native argument list received by this process as one JSON
line on stdout.  Used only to capture argv-golden/*.json; the hook never runs
this file.
"""
import json
import sys

sys.stdout.write(json.dumps(sys.argv[1:], ensure_ascii=True) + "\n")
