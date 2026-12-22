# Response to TDD Test Correctness Review

Reviewed against the actual working copy at `C:\git\cc\pretoolhook` (branch
`linux_ast`, commit `2599552` plus the follow-up fixes).

Overall: the review is substantially correct. Most findings identified real
test-correctness bugs or missing coverage and have been fixed in the test suite.
A few statements did not match this checkout and are corrected below.

## Accepted and fixed

1. **1.1 `-Slice all` / S0-S1 vs S7 contradiction.**
   Accepted. `Run-Tests.ps1` now distinguishes a slice-specific run from an
   all-slices run:
   - S0/S1 pin checks require `"legacy"` only when run as their own slice.
   - In all-slices mode they require an explicit valid `bash_ast` block
     (`classifier` in `legacy|ast`), so a post-S7 full run is possible.
   - S7 no longer requires every fixture (including `test/config/live`) to be
     `"ast"`; it checks the root `config.json` switch and keeps the live
     fixtures pinned to `"legacy"` per Design 8.12.3 / Spec BA-S0-09.

2. **1.2 Hardcoded fixture baseline.**
   Accepted in principle. The hardcoded `54/33` count was removed. The check now
   derives expected load/failure from fixture names (`bad`, `overlap`,
   `emptyrunner`) and verifies every fixture that should fail still fails.
   `config-check` was added to the skipped directories defensively.
   Correction: in this checkout there are **87** fixture configs (54 load /
   33 fail), not 91/57/34, and there is no `config-check` folder. The review was
   apparently run against a different working tree/path.

3. **1.3 `BA-S3-E34`.**
   Accepted; changed `expected` to `ask` to match its description and Design
   8.4.8.

4. **1.4 `META-S0-08`.**
   Accepted; removed the premature `legacy-decision` positive assertion from
   S0. `META-S0-08` is now an ordinary passing control. `legacy-decision`
   behavior is covered once `BashAstLog` exists in S3.

5. **1.5 S2 vacuous / missing `shell-source`.**
   Accepted; `shell-source` assertions were added to every `test-cases.s2.xml`
   case and a new `meta-shell-source-checks.xml` verifies that a wrong
   `shell-source` assertion fails. The `ide="auto"` payload note is also
   documented for the implementation (must use the majority-vote fallback
   path without a decisive timestamp).

6. **1.6 `BA-S1-23` over-constraint.**
   Accepted; golden now only requires `ok: false` (matching G3 in Design 8.3).

7. **1.7 `fd` type.**
   Accepted; the contract now explicitly states `redirects[].fd` is an integer
   or null. Added `BA-S1-67` (`cat 0< file.txt`) to cover stdin tracking on
   explicit fd 0.

8. **1.8 request-timeout race.**
   Accepted; `BA-S3-56` now uses the deterministic `$script:BashAstOverride`
   seam to simulate a request timeout instead of racing a 1 ms timeout against
   a 0.31 ms warm parse.

9. **1.9 weakened assertions.**
   Accepted:
   - `BA-S5-14` now asserts both passes (`ast` + `legacy-decision`), and a
     legacy-pass companion case was added.
   - `BA-S3-79` now has a runner check that the ssh wrapper sub-result Command
     is exactly `ssh web1`.

## Missing cases added

- `BA-S3-80` deterministic wall-clock budget seam test (`max_wall_ms`).
- `BA-S0-09` Sync-Fixtures pin guard run in an isolated temp tree.
- `BA-S3-55` expected_versions handshake mismatch case (`config.expected-mismatch.json`).
- TestRunner warning check when `-ConfigPath` is omitted (isolated mirror).
- `META-S0-04` now omits `bash-classifier` (tests fixture config default).
- `shell-source` passing/failing meta checks.
- Repo-root `config.json` S6 rule sync check.
- Denied `ENV` variable case.
- `SRANDOM`, `OPTIND`, `HISTCMD`, `declare -i`, `typeset -i` cases in strict
  and lenient suites.
- Remote Linux `> NUL` redirect case.
- Cross-grammar parse-error no-silent-reroute cases (PowerShell text in bash
  outer shell, bash text in PowerShell outer shell).
- Wrapper recursion depth > `max_depth` and `max_requests_per_call` budget
  cases.
- `xargs` P4 guards 2 and 3.
- `KnownHostsCommand` cases and explicit `Get-NativeArgv` post-head `Argv`
  indexing documentation.

## Corrections to the review

1. **Missing edge 8 (NUL).** Remote `ssh web1 "cd /etc && curl -s -o NUL
   http://x"` was already covered by `BA-S6-E17`; only the remote redirect form
   (`> NUL`) was missing (now added).
2. **Missing edge 11 (`xargs`).** Guard 1 (inner shell head) was already covered
   by `BA-S3-26` (`echo a | xargs sh -> ask`). Guards 2 and 3 were missing (now
   added). The review's cited `BA-S3-E25` "allowed xargs grep" does not exist in
   this repo; `BA-S3-E25` is a remote system-write ask case.
3. **Counts/paths.** This checkout has **87** existing fixture configs
   (54 valid / 33 invalid) and no `C:\git\cc\pre-tool-use-hook` clone; after
   these fixes the `bash-ast` folder has **47** `config*.json` fixtures, not
   39.
