# Testing Grappa

The canonical "how to run tests" runbook. Every other doc points here;
this file points back at script comments + CLAUDE.md for rules.

If you find test-running instructions in another doc that contradict
this file, **this file wins**. Open a PR to delete the duplicate.

## The three gates

Grappa has three independent test stacks. They run in different
sandboxes, catch different classes of bugs, and live in different
directories.

| Gate              | Scope                          | Where the source lives           | How to run             |
|-------------------|--------------------------------|----------------------------------|------------------------|
| **Elixir**        | server logic, OTP, REST, channels | `test/grappa/`, `test/grappa_web/` | `scripts/test.sh`      |
| **cic vitest**    | TS unit tests in jsdom         | `cicchetto/src/__tests__/`       | `scripts/bun.sh run test` |
| **e2e Playwright**| full-stack browser flows       | `cicchetto/e2e/tests/`           | `scripts/integration.sh` |

**`cicchetto/src/__tests__/` is the ONLY place a cic unit test may live
(#1582)** — the row above used to name it without saying "only", and that
gap was not harmless. Two more locations grew alongside it,
`cicchetto/src/lib/__tests__/` and co-located `cicchetto/src/lib/*.test.ts`,
and five modules ended up tested from two of them at once; for
`mobilePanel` and `channelTopic` the module's verbs were PARTITIONED across
the pair, so a verb missing from the file you opened told you nothing. All
three locations are now one. Enforced by the `test location` stage of
`scripts/bun.sh run check`, because the doc line alone demonstrably did not
hold: it has named this directory since 2026-05-24 and the second location
was created the same day. A test file for a module that already has one goes
INTO that file, not beside it.

Two roots outside `src/` are also collected by the same vitest run, by
deliberate exception in `cicchetto/vitest.config.ts`:
`e2e/fixtures/**/*.test.ts` and `e2e/reporters/**/*.test.ts` — the parts of
the Playwright fixtures and reporters that carry LOGIC rather than driver
calls (#806, #1584). They are matched on `.test.ts` alone, never `.spec.ts`,
so `e2e/tests/*.spec.ts` stay Playwright's.

The CI pipeline runs all three on every push to main. Both `ci.yml`
(Elixir + lint + audit + cic) and `integration.yml` (Playwright)
must be green for the commit to count.

`integration.yml` is **four jobs, not one** (#1519): the suite is split
with Playwright's `--shard`, each leg booting its own stack. Read the
aggregate off **`integration (all shards)`** — the one check that is red
whenever any shard is. Per-shard artifacts are suffixed
(`playwright-traces-shard-2`, `container-logs-shard-2`, …), because
`upload-artifact` refuses a duplicate name inside a run. Locally nothing
changes: `scripts/integration.sh` with no argument still runs all 759.

## Quick reference

```bash
# Server (Elixir)
scripts/test.sh                          # full suite, --warnings-as-errors
scripts/test.sh test/grappa/foo_test.exs # one file
scripts/test.sh --only integration       # one tag
scripts/test.sh --seed 0                 # deterministic order (debug seed-dependent failures)
scripts/test.sh --cover                  # coverage

# cic (Solid / TS)
scripts/bun.sh run test                  # vitest
scripts/bun.sh run check                 # every static cic gate, biome + tsc on src AND e2e (#484); all stages run, union of failures (#1469)

# Full CI gate locally
scripts/check.sh                         # mix ci.check + wireTypes drift gate + bats

# Individual gates (faster than check.sh for iteration)
scripts/format.sh --check                # mix format --check-formatted
scripts/credo.sh                         # mix credo --strict
scripts/dialyzer.sh                      # mix dialyzer
scripts/mix.sh --env=dev sobelow --config --exit Medium
scripts/mix.sh --env=dev deps.audit      # hard CVE gate — NO ignore list, same as CI
scripts/mix.sh --env=dev hex.audit       # advisory-only (#147); ci.check runs it `|| true`
scripts/mix.sh --env=dev doctor

# Bash dispatchers (bin/grappa)
scripts/bats.sh                          # all bats specs: test/bin/ test/infra/ test/scripts/
scripts/bats.sh test/bin/grappa_test.bats

# Release image — deploy it for real and probe it (#1162).
# Read the number from VERSION rather than hardcoding one: a literal
# here goes stale at the next release and nothing fails when it does.
# The PREVIOUS release is derived for the same reason (#1952) — the
# upgrade probe needs it, and the driver refuses to run without it.
V=$(cat VERSION)                         # 1.2.0 as of this line
P=$(infra/packaging/previous_release_tag.sh "v$V")   # e.g. v1.5.1
docker pull ghcr.io/vjt/grappa:v$V
docker pull ghcr.io/vjt/grappa:$P
GRAPPA_IMAGE=ghcr.io/vjt/grappa:v$V GRAPPA_SMOKE_VERSION=$V \
GRAPPA_PREVIOUS_IMAGE=ghcr.io/vjt/grappa:$P GRAPPA_SMOKE_PREVIOUS_VERSION=${P#v} \
  scripts/smoke-release-image.sh

# E2E (Playwright + real testnet)
scripts/integration.sh                   # full suite, cold bring-up + tear-down
scripts/integration.sh --grep "UX-6 K"   # one spec or pattern
scripts/integration.sh --project chromium --grep "UX-6 K"  # one project
scripts/integration.sh --project chromium --grep "UX-6 K" --repeat-each 3
scripts/integration.sh --shard=2/4       # exactly what CI's shard 2 runs (#1519)
scripts/integration.sh --stacks 3        # 3 shards on 3 local stacks at once
KEEP_STACK=1 scripts/integration.sh ...  # leave testnet up after run for iterative debugging
scripts/testnet.sh up|down|status|logs <svc>|probe|shell <svc>
```

`scripts/check.sh` is the canonical pre-commit / pre-merge gate. Run it
clean before claiming LANDED — per `feedback_landed_claim_evidence`,
"LANDED" requires `scripts/check.sh` exit-0 with literal tail evidence,
not "format ✓ credo ✓ dialyzer ✓" hand-waving.

## Bootstrapping a fresh worktree (#1820)

A new worktree carries the source and nothing else — no submodules, no
`node_modules`. Every failure that produces is documented in this file
already; what was missing is the ORDER, and one step that no operational
doc stated at all (step 4). This section points at the paragraphs rather
than restating them.

**A docs-only branch needs none of this.** Every step below is a
precondition for RUNNING a gate, not for having a worktree.

**1. Submodules do not come with a worktree.** `.gitmodules` lists
**three** — `vendor/bats-core`, `cicchetto/e2e/infra` and
`frontends/shottino/vendor/libdatachannel` — and all three are empty
until initialised. In a worktree the init REQUIRES
`-c protocol.file.allow=always`: the clone comes from the superproject's
own local module store over `file://`, which the CVE-2022-39253
mitigation blocks by default (#592).

**You are walked through TWO of the three.** `scripts/bats.sh` auto-inits
`vendor/bats-core`, `scripts/testnet.sh` auto-inits `cicchetto/e2e/infra`,
so for those the by-hand form is a fallback: the commands, the `git
submodule status` reading, and the ⛔ never-`rsync` rule are in **trap 5**
of "Five e2e gate traps that fake a green (or a red)", with the one-liners
repeated under "When the test stack itself is broken".

**`frontends/shottino/vendor/libdatachannel` has no auto-init, and no
gate in this file needs it.** It is a precondition of the opt-in
`make -C frontends/shottino call` helper only — never `make all`, and
`make check` deliberately links a hand-written `<rtc/rtc.h>` stub so it
runs without the submodule (#880). Skipping it is the normal case; it is
named here because a bootstrap list that counts two leaves whoever builds
`call` with neither a step nor a warning. The command and why the helper
is opt-in: `frontends/shottino/docs/CALLS.md` → "The helper, as it
stands"; `make call` also fails with that exact command rather than a
bare cmake error. Note that CALLS.md's form carries no
`protocol.file.allow` — it is not written for a worktree.

Note the exit cost before you init anything: once ANY submodule has been
initialised here, `git worktree remove` needs `--force` for the life of
the worktree — `docs/OPERATIONS.md`, "Fresh-worktree e2e submodule
gotcha".

**2. TWO `node_modules` trees, both per-worktree.**
`cicchetto/node_modules` (vitest, tsc, vite, biome) and
`cicchetto/e2e/node_modules` (`@playwright/test`, `@types/node`,
`irc-framework`) — unlike the bun download cache at `runtime/bun-cache`,
which every worktree shares. "A fresh worktree has no `node_modules`"
below has the two signatures an absent tree produces (`exit 127`, and
`Cannot find type definition file for 'node'`, which is an ABSENT
TOOLCHAIN reported as a type error) plus the third state: an
`e2e/node_modules` that exists and is EMPTY.

**3. `scripts/bun.sh` self-heals both, on demand, for every non-install
verb.** The wrapper is the answer; a bare `vitest` / `tsc` / `biome` is
the question. Either signature in step 2 means you invoked something
other than the wrapper — or that the install failed earlier in the same
run.

**4. Cloning `node_modules` from another worktree is `cp -Rc`** — a CoW
clone of `cicchetto/node_modules` from a tree that already has one. This
is "the documented `cp -Rc` procedure" the lock-drift paragraph below
names; it was recorded in `docs/DESIGN_NOTES.md` (2026-08-20, #1571) and
stated in no operational doc until this section. `-c` is macOS `cp(1)`'s
`clonefile(2)` flag (`man cp`), which falls back to a plain copy when the
target filesystem cannot clone; nothing in this repo states an equivalent
for another `cp(1)`, so confirm your own before copying the flag.
**It copies whatever is there**, so it is safe only when the donor's
content is what `bun.lock` pins — `scripts/bun.sh run check`'s `lock
drift` stage is what proves that, and it prints the cure
(`scripts/bun.sh install --frozen-lockfile`).

**5. Checking the donor by hand: hash `cicchetto/bun.lock`, and nothing
else.** It is the only lock file in the tree. There is no
`cicchetto/e2e/bun.lock`, and `cicchetto/e2e/infra` is a SUBMODULE, whose
checked-out commit the superproject records as a gitlink — `git submodule
status`, never a lock at that path. Hashing a path that does not exist
fakes a measurement the moment a pipe is involved:
`cat cicchetto/e2e/bun.lock 2>/dev/null | md5` prints
`d41d8cd98f00b204e9800998ecf8427e`, the md5 of the EMPTY STRING, at
rc 0 — donor and target "agree" because neither was read. Hash the path
directly instead (`md5 -q <path>`: rc 1 and a loud `No such file`). Same
class as "`| tail -N` on a gate script eats the verdict AND the exit
code" below. And equal digests are a precondition, not the proof — the
`lock drift` stage in step 4 is the proof.

## Architecture: why the scripts exist

**NEVER run `docker`, `docker run`, `docker exec`, or `docker compose`
directly — on the host or from an agent.** The agent-security-guardrails
hook prompts on EVERY raw docker invocation, which wedges an unattended
session indefinitely (a ~55-minute stall while vjt was away, 2026-07-14).
ALWAYS go through an allowlisted `scripts/*.sh` wrapper
(`scripts/test.sh`, `scripts/check.sh`, `scripts/bun.sh`,
`scripts/integration.sh`, `scripts/testnet.sh`, `scripts/db.sh`,
`scripts/mix.sh`, …) — never the raw command. If no wrapper covers what
you need, add one (or extend an existing script); do not reach for raw
docker "just this once." This is a hard rule: the wrappers are the ONLY
sanctioned door to the container runtime.

The container IS the runtime. **Never run `mix` or `bun` on the host.**
Every script is a thin wrapper around `docker compose run --rm <svc>
<task>` that:

* exports `CONTAINER_UID` / `CONTAINER_GID` from the host operator
  (so bind-mounted writes land with the right ownership — Linux
  hits this hard, Docker Desktop on macOS translates transparently);
* cd's to the **main** repo (worktree-aware via `scripts/_lib.sh`)
  so the docker compose project name + image cache + named volumes
  are shared across all worktrees;
* bind-mounts the **worktree's** source files (`lib`, `test`,
  `config`, `cicchetto/src`, etc.) so the code under test is the
  worktree's, not main's.

This means: from any worktree, `scripts/test.sh` runs the worktree's
Elixir source against the shared `_build`/`deps` cache. PLT, hex
mirror, bun cache survive across worktrees + sessions.

**Invoke scripts from the worktree ROOT, not a subdir.** `_lib.sh` sets
`SRC_ROOT="$PWD"` only when the cwd is a git-worktree root (detected by
`lib/` + a `.git` *file*); from anywhere else — including the worktree's
own `cicchetto/` subdir — it falls back to the **main** repo. So
`scripts/bun.sh run test` / `run check` run from `<worktree>/cicchetto`
silently tests / typechecks **main's** source, passes green, and never
touches your worktree changes. The tell: the test COUNT doesn't move when
your new tests should have added to it — or `run check` reports 0 tsc
errors on a type error you KNOW you just introduced (a brand violation, a
new `error TS`), because it's typechecking main, not your branch. Always
`cd <worktree-root>` first; verify a run hit the worktree by checking the
count reflects your additions, or that a deliberate error is actually
caught.

**A red `run check` covers every stage, and says so (#1469).** It used to be
`biome check && tsc --noEmit && tsc --noEmit -p e2e/tsconfig.json`, so a red
told you the FIRST stage failed and nothing about the rest — and formatting,
the cheapest and most frequent failure, sat first. Measured three times in one
day, a cosmetic complaint hid two, then three, genuine type errors for as long
as it lasted. `cicchetto/scripts/check.ts` now runs every stage and exits
non-zero if ANY did, closing with `check summary — N stages ran, M failed`.
Read that line: it is what tells you the red is complete. It also passes
`--max-diagnostics=none`, because biome's default ceiling of 20 truncated the
one real error behind this tree's 59 standing warnings — a red naming no file
at all. `run build` still short-circuits on purpose: there `tsc` is a
precondition for `vite build`, which WRITES `dist/`, so the second stage must
not run when the first is red.

**The stage "raw texts" is red on an English text written in the code (issue
362).** A text that a person reads goes in `cicchetto/src/locales/en/` and is
shown with `t()` or `rich()` from `lib/i18n.ts` ([`TRANSLATING.md`](TRANSLATING.md)).
A change there needs no translation: a text without one shows in English, and no
test is red for it. Before a translation or a release, `scripts/bun.sh run
update:locales` brings `messages.pot` and every `.po` up to date and marks as fuzzy
the translations of a text that changed; `missing:locales` lists what is left. With a
directory of translated `.po` files as its argument (inside `cicchetto/`, which is
all the container sees), `update:locales` also fills the empty texts from there. The
counts are exact in both directions, so a file with fewer raw texts needs a lower pin in
`cicchetto/scripts/raw-texts-pin.json`, in the same commit. A string that no
person reads goes in `EXCLUSIONS` (`raw-texts-core.ts`), with its reason. A file
with no text left between two tags must also leave the last override of
`cicchetto/biome.json`; the stage says so.

**Numbers, sizes, durations and lists have one place each**, and
`localeDateGuard.test.ts` is red on `toLocaleString` or an `Intl` formatter
anywhere else: numbers and lists in `lib/i18n.ts`, spans and "ago" in
`lib/duration.ts`, sizes in `lib/formatBytes.ts`, dates in `lib/dateFormat.ts`.

**A screen that gets translated adds itself to
`issue362-pseudo-language.spec.ts`.** Open it after `speakPseudo(page)` and call
`expectAllPseudo`: it is red on any plain letter on the screen, and on a box that
a text 40 % longer does not fit. It is the only net that sees a single English
word in code.

**The browser specs run in English, whatever the machine speaks.** The page takes
its language from the browser, so `playwright.config.ts` says `locale: "en-US"`; a
spec about another language says its own with `test.use({ locale })`.

**The same scenes can speak a real language.** `E2E_LANGUAGE=de
scripts/integration.sh --project=chromium tests/issue362-pseudo-language.spec.ts`
(the `-console` and `-encrypted` specs too) runs them in German and leaves a
picture of every checked screen in `test-results/look/de/<project>/`. Copy the
pictures out before the next run: it wipes `test-results`. The fit check does not
see everything, so look at them after a change to a layout or to the texts. In a
scene, store `SPOKEN` (`fixtures/pseudo.ts`) and never `"it"`. CI runs the
pseudo-language only.

**`scripts/bun.sh run build`/`run check` can FALSE-PASS a type error in a
`src/__tests__/*` file.** `tsc`'s incremental `*.tsbuildinfo` cache (under
`node_modules/.tmp/`) lets a stale build skip re-checking a changed test
file, AND vitest never typechecks (esbuild strips types), so a bad
type-only import (e.g. importing a non-re-exported type) sails through
both gates while the **e2e `cicchetto-build-test`** (clean `oven/bun:1`,
no warm cache) fails the whole suite with `error TS####`. The authoritative
cic type gate is therefore the e2e build, not a worktree `bun run build`.
To get the honest answer locally without the full e2e: `find cicchetto
-name '*.tsbuildinfo' -delete` then re-run `scripts/bun.sh run build`. For
the clean-cache truth, run the full e2e (`scripts/integration.sh`) — its
`cicchetto-build-test` stage is the warm-cache-free build. Do NOT hand-roll
a raw `docker run oven/bun:1 …` to replicate it (that trips the docker
guardrail above); the e2e stage already IS that clean build, through the
wrapper.

**`run check` is the ONLY static gate over `cicchetto/e2e` (#484).**
`scripts/check.sh` runs no cic gates at all, and the Playwright runner
esbuild-strips types without checking them, so before #484 the e2e suite had
no typecheck and no lint anywhere — 26 type errors had accumulated across 18
files, four of them always-false comparisons. `check` is now `biome check &&
tsc --noEmit && tsc --noEmit -p e2e/tsconfig.json`, and biome's
`files.includes` covers `e2e/**`. Both compile through **cicchetto's**
TypeScript (`e2e/package.json` no longer carries one of its own — one repo,
one compiler version, pinned by `cicchetto/bun.lock`). The e2e project's own
deps (`@playwright/test`, `@types/node`, `irc-framework`) come from
`e2e/package.json`; `scripts/bun.sh` installs them on demand exactly as it
does `cicchetto/node_modules`, and the CI job runs `bun install --cwd e2e`
before `bun run check`. To run just the e2e half:
`scripts/bun.sh x tsc --noEmit -p e2e/tsconfig.json`.

**A fresh worktree has no `node_modules`, and the failures that produces
look like your code.** `vitest`, `tsc`, `vite` and `biome` all live in
`cicchetto/node_modules`, which is per-worktree — unlike the bun download
cache at `runtime/bun-cache`, which every worktree shares. Without an
install the first `run test` / `run build` / `run check` dies with
`vitest: command not found` (exit 127 — no toolchain, not a test
failure), and the e2e half of the #484 gate fails with `Cannot find type
definition file for 'node'`, which is an ABSENT TOOLCHAIN reported as a
type error: do not go hunting for the bad import. `scripts/bun.sh`
self-heals both trees, pre-installing on demand for every non-install
verb. Either signature means you invoked something other than the
wrapper, or the install failed earlier in the same run — scroll up.

**A worktree that ran the testnet has an `e2e/node_modules` that exists
and is EMPTY**, because `cicchetto/e2e/compose.yaml` mounts a named volume
at `/work/node_modules` inside the `.:/work` bind and docker materialises
that mount point on the host. Until #1311 the self-heal tested existence
only, so those worktrees skipped the install and hit the `@playwright/test`
signature above; the guard now tests for CONTENT, and absence and
emptiness are one state. If you see the self-heal install on a tree that
looks populated, check whether it holds anything.

**A populated `node_modules` can still be the WRONG one, and `check`'s
first stage is what says so (#1571).** The self-heal above asks whether the
tree has content, never whether that content is what `bun.lock` pins — and
#1571 measured a main checkout whose biome was three minor versions off the
lock, silently cloned into every worktree by the documented `cp -Rc`
procedure. A verdict from an unpinned toolchain is unattributable in both
directions: a rule that only fires on the newer version passes here and
fails in CI, and one that only fires on the older fails here against code
CI would accept. The `lock drift (node_modules vs bun.lock)` stage compares
the two and names every package that disagrees; the cure it prints is
`scripts/bun.sh install --frozen-lockfile`. It exits **3** without printing
any number when one of its own known-answer controls fails, so a zero from
it is never the sound of an instrument that measured nothing.

**Documented limitation: the stage does NOT judge binaries for another
platform, and those CAN be stale.** biome and rolldown ship a JS wrapper
plus one binary package per platform, and `bun install` only resolves the
one matching the platform it runs on. Every gate here runs bun inside a
LINUX container, so on a macOS host the `*-darwin-*` packages are whatever
the last host-side install left — measured 2026-08-20:
`@biomejs/cli-darwin-arm64` at 2.4.13 against a lock pinning 2.5.8, three
months older than its linux siblings, while the container executed the
pinned 2.5.8 from the same tree. No gate reaches them (`bun`, `bunx` and
`biome` are not on the host PATH, and nothing outside the container invokes
them), and no command the project documents can refresh them, so making the
gate red on them would be a red nobody could clear. What CAN reach them is
a direct `cicchetto/node_modules/.bin/<tool>` call or an editor
integration: if you use one, read its version yourself
(`./cicchetto/node_modules/.bin/biome --version`) and do not treat its
verdict as the gate's.

**`scripts/bun.sh run check` counts a biome FORMAT violation as an
ERROR, and hides which file it came from.** `check` starts with `biome
check`: a line biome would reflow (a long `foo({ a, b, c })`
call it wants multiline, say) is enough to exit 1 — and `&&` then skips
`tsc` entirely, so the type gate never runs. The diagnosis is the hard
part, because biome truncates its own output: your file's error can sit
inside "Diagnostics not shown: N" while the listed files are ones you
never touched, and the summary reads only `Found 1 error`. `grep "error
TS"` finds nothing, because it is not a tsc error. `mix format` does not
cover cic, so nothing else catches it first.

So **format before you gate**: after editing any `cicchetto/src/**` or
`cicchetto/e2e/**` file, run `scripts/bun.sh x biome check --write <the files
you touched>` — your files ONLY, never a bare `--write`, which reformats
unrelated files and balloons the diff. To read the real diagnostic instead of the
summary, isolate it: `scripts/bun.sh x biome check <your files>
--max-diagnostics=100`. Do NOT append `--max-diagnostics` to `bun run
check` — the composite script forwards it to `tsc`, which rejects it.

Bash 4+ required (`declare -ag` shebangs to `#!/usr/bin/env bash` so
PATH picks Homebrew bash 5 on macOS). `brew install bash` if missing.

## What each script actually runs

The authoritative source is the comment block at the top of each
`scripts/*.sh`. Two-line summary here:

* **`scripts/test.sh`** → `scripts/mix.sh --env=test test --warnings-as-errors "$@"`. Forces `MIX_ENV=test` (auto-detect would use the live container's env, usually dev/prod, breaking sandbox).
* **`scripts/check.sh`** → `scripts/mix.sh --env=dev ci.check` + `mix grappa.gen_wire_types --check` (wireTypes drift gate) + `mix grappa.wire_pin --check` (#1393d — the protocol version moved with the wire shape; a SEPARATE gate because the drift one has no BEFORE and answers `in sync.` for a regenerated additive field, measured) + `mix grappa.ratchet --check` and `scripts/ratchet-gate.sh` (issue 2690 — Session.Server's state keys and callback clauses and every boundary's `deps:` count against `priv/ratchet/ratchet.pin`, and a DESIGN_NOTES line in the same commit as any raise) + `scripts/bats.sh`. The `ci.check` alias (in `mix.exs`) chains: compile (warnings as errors), format check, credo, deps.audit, hex.audit, sobelow, `cmd env MIX_ENV=test mix doctor`, `cmd env MIX_ENV=test mix test --warnings-as-errors`, dialyzer, docs. Doctor shells out to `:test` since #621: in `:dev` it counts a module's functions from the source AST but reads doc/spec presence from the beam, so every `Mix.env() == :test`-gated helper is scored as undocumented, and `elixirc_paths` omits `test/support` there. `:test` is a strict superset on both axes, and matches the workflow's single `mix doctor` step. The `ci` workflow runs the same gates — including the wireTypes drift check since #767 — but it re-lists them by hand in YAML rather than invoking this script, so the two lists mirror each other only for as long as someone keeps them in step. A gate added here is not in CI until it is added there too; #767 was one instance of that (the drift gate was local-only, and a stale `wireTypes.ts` survived a merge with CI green).
* **`scripts/bun.sh`** → oneshot `oven/bun:1` against `cicchetto/`. `run test` = vitest. `run check` = the lock-drift stage (#1571) + biome + tsc over `src` AND `e2e`. `install`, `add`, etc. forward to bun.
* **`scripts/bats.sh`** → host-side bats v1.9.0 (submodule at `vendor/bats-core`) against `test/bin/`, `test/infra/` and `test/scripts/`. NOT containerised — bats tests host-side bash (`bin/grappa`, the deploy scripts, the cloud installer). There is no compose involvement in the runner: the container is reached only transitively, when a test exercises a verb that shells out to docker, and those tests stub `docker` on `PATH` rather than touching a real one. So this gate needs no stack up.
* **`scripts/release-image.sh`** → the RELEASE image (`Dockerfile.release`), not the compose dev stack. `build` buildx-loads it locally; `fresh-boot` wipes the scratch volume and bare-runs it with nothing but `PHX_HOST` (the documented one-liner — the point is that everything else must come from the image and the volume); `warm-boot` does the same on the EXISTING volume; `oneshot <args…>` runs a throwaway container against that volume; `logs` / `down [--volume]` clean up. This is the reproduction for #862 and #867, both of which were found by hand-typing docker commands because no wrapper reached this artifact.
* **`scripts/smoke-release-image.sh`** → brings a box up from `$GRAPPA_IMAGE` through the real `infra/docker/get.sh` → `deploy.sh` release path (`GRAPPA_RAW_BASE=file://<checkout>`, so get.sh's mirror list is under test too), then probes it over HTTP and tears everything down. Since #1952 it also upgrades `$GRAPPA_PREVIOUS_IMAGE` in place to the candidate and boots the candidate on hostile substrates. Dedicated container/volume names (`grappa-smoke*`), so it cannot eat an operator box. Requires BOTH images to be present locally — **an unavailable image fails the run, it never skips it**, and that now includes the upgrade fixture: a run that quietly fell back to five same-version probes is the state #1952 closed. See "The release-image smoke" below.
* **`scripts/integration.sh`** → `scripts/testnet.sh up` → `docker compose run --rm playwright-runner npx playwright test "$@"` → trap-on-exit `scripts/testnet.sh down`. `KEEP_STACK=1` opts out of tear-down.
* **`scripts/testnet.sh`** → manages the stack standalone. `up` boots hub + leaves + services + grappa-test + nginx-test + seeder. `down` tears down + wipes `runtime/e2e/`. `probe` connects an oper-up client to leaf4 for `/links` + `/stats l`.

**`check.sh` pins the whole run to `MIX_ENV=dev`** because `ci.check`
invokes credo, sobelow and ex_doc, all `only: [:dev, :test]` deps. Exactly
two sub-steps escape the pin with `cmd env MIX_ENV=test`: the test run
(inside an alias a bare `mix test` inherits `:dev`, so the Repo never gets
the Sandbox pool and the run is corrupt) and, since #621, doctor.

**There is exactly ONE doctor run and it lives in the alias — do not add
a second to `scripts/check.sh`.** #75 (a four-red-commits post-mortem)
once added a second one, because the alias's doctor was pinned to `:dev`
and so never scanned `test/support` the way the GitHub job does. That
left two runs, one of them scoring every `Mix.env() == :test` seam as
undocumented. Making the alias's run the `:test` one collapses them into
a single honest run identical to the workflow's single `mix doctor` step
— local equals CI by construction rather than by hand. Re-adding the
second run re-opens both defects.

## The release-image smoke (#1162)

`test/infra/`'s 20+ bats suites cover the deploy **scripts** with `docker`
stubbed on `PATH`: every assertion is about which file a verb writes and
which flags it would pass. That leaves one class completely uncovered —
the deployment that succeeds at every script step and is still broken,
which is exactly #1161 (container up, API answering, env well-formed,
frontend 404 because a variable pointed one directory to the left).

`scripts/smoke-release-image.sh` is the gate for that class. It runs in
`release.yml`'s `smoke` job — on a tag against the **published**
`ghcr.io/<owner>/grappa:v<version>`, and on a `docker_validation` dry-run
against the amd64 image re-exported from that run's build cache (which is
what finally makes the documented "mandatory workflow_dispatch smoke
before a real tag" smoke something). It is also runnable by hand, see the
quick reference.

Every assertion has a mutant that kills it — measured, not asserted.
Reproduce a row by deriving a one-line mutant image
`FROM ghcr.io/vjt/grappa:latest` and pointing `GRAPPA_IMAGE` at it
(the count of probes is deliberately not stated here: it has already
rotted once, and the script is the roster):

| Assertion | Mutation that kills it | Observed |
|---|---|---|
| `GET /` is 2xx | `ENV CIC_DIST_ROOT=/app/cicchetto-dist/assets` (#1161 verbatim) | 404 |
| the body parses to a bundle hash | mangle the `<script type="module">` tag in `index.html` | 200, no tag |
| the named chunk arrives as JavaScript | `RUN rm -rf /app/cicchetto-dist/assets` | 200 `text/html` |
| `/api/config` reports the expected version | deploy an older published tag | reports the older version |
| a restart keeps `/data/grappa.env` | drop the `[ ! -f "$secrets_file" ]` guard from the entrypoint | hash changes |
| the shipped bundle carries a populated credit roll (#1834) | build the image with no `--build-arg GRAPPA_CREDITS`, i.e. the pre-#1834 recipe | the degraded `{"sha":null,"date":null,"contributors":[]}`, quoted in the failure |
| …and the probe can still SEE one | rename the payload's `"sha"` key in a shipped chunk | "neither shape present" — it fails blind rather than passing quietly |
| the boot writes nothing outside `/data` (#1952) | point `GRAPPA_IMAGE` at `v1.5.0`, the last release with the #1945 default | `A /app/runtime`, `A /app/runtime/peer_avatars`, `C /app` |
| …and `docker diff` can still SEE a layer write | none needed — the probe plants `/app/runtime` itself and re-reads | an empty diff is what a blind oracle gives, so this control is not optional |
| the image boots with a cwd it did not choose (#1952) | `--workdir /` on any image predating this slice | `bin/grappa: not found`, `MIGRATION FAILED`, `exited/1` |
| the upgrade fixture really is the OLDER release | point `GRAPPA_PREVIOUS_IMAGE` at the candidate's own ref | refused before any container starts |

Two of those are worth knowing on their own. **A missing hashed chunk is
served as the SPA shell with 200 and `content-type: text/html`** —
`Plug.Static` misses and the history fallback answers, so a browser gets
HTML where it expects a module and white-screens; status-only assertions
are blind to it. And **the never-rotate probe needs a second container
shape**: under `deploy.sh` every secret rides in from the host env file,
so the entrypoint's first-boot bootstrap (#862) never fires there. Only a
bare `docker run` with just `PHX_HOST` generates them onto `/data`.

**The two credit-roll rows were measured on the DIST, not on a booted
mutant** — the two `docker build --target cic` outputs, with and without
the build arg, run through the probe's own assertion block. The probe
reads the shipped chunks either way, so what the shortcut skips is the
container, not the oracle. Stated because the rest of this table was
measured the long way and the difference should not have to be guessed.

⚠️ **This probe asserts a RELEASE build, and a naked local build fails
it — deliberately.** `.git` is `.dockerignore`d, so an image from a plain
`docker build -f Dockerfile.release .` legitimately bakes the degraded
roll; `release.yml` derives the payload on the runner and passes
`--build-arg GRAPPA_CREDITS` (#1834). Smoking a hand-built image means
passing that arg too — see § "The published release image" in
`docs/OPERATIONS.md`. The asymmetry is the point: the naked build must
keep degrading honestly, the shipped image must not.

**The version seam (#1952).** The upgrade probe boots the previous
release on a fresh volume, writes state through it, stops it and starts
the candidate on that same volume — previous → candidate only, since a
downgrade is a different question with a different answer. How many
migrations must run is DERIVED from the two images (the previous booted
on an empty volume, so what is applied there is exactly its own set)
rather than naming a migration that would go stale.

**All FOUR hostile shapes now run (#1952b).** Each gets a first boot of
its own on a fresh volume, and each carries a `docker inspect` ARM CHECK
that must come back `true` — without it, a flag docker silently stopped
honouring turns the shape into an ordinary boot reporting green. Two of
them arrived later than the others and are worth reading before touching
either:

* **an arbitrary uid (`--user 65534`)** was first refused as
  unconstructible, on a mechanism that is real and an inference that is
  not. Docker re-seeds an EMPTY named volume's ownership from the image
  on every mount — but only while it is empty, so one zero-byte file
  inside makes a `chown -R` stick. `hostile_boot` therefore takes the
  `uid:gid` its `/data` must be handed to as a required argument.
  Measured, the same fixture on the two releases: v1.5.1 `/healthz` in
  2s, v1.5.0 `exited/1` on `(File.Error) could not make directory (with
  -p) "runtime/peer_avatars"` — #1945 verbatim, and note the RELATIVE
  path. Control: v1.5.0 with the baked user on an ordinary volume boots
  healthy, so the red is the uid and not the release.
* **a volume over `/app`** boots, and that is not the same sentence for
  both readings of it. An empty BIND mount leaves no release to run and
  the container cannot even be created (`created/127`); a NAMED volume
  is seeded from the image at first mount and comes up. Boot alone does
  not discriminate — both releases answer `/healthz` — so this shape
  also compares the release root after the boot against the one the
  image ships (`ls -1A`, hidden entries included, with a non-empty
  guard and a planted-`runtime/` canary). It must: `docker diff`, the
  oracle for "the boot wrote nothing outside `/data`", never reports
  what is under a mount and answers **zero lines** for v1.5.0 on this
  substrate, while the volume grows `runtime`.
  ⚠️ **A green here does NOT mean the shape is supported.** The copy-up
  happens once, while the volume is empty; recreate the container on a
  newer image and it still boots the OLD release — measured, `:v1.5.1`
  on a v1.5.0-seeded volume reports the new tag to `docker inspect` and
  `1.5.0` to `/api/config`. That is why the driver destroys that volume
  before the run AND in the teardown.

`test/infra/release_hostile_matrix_test.bats` is the PR-time half —
nothing in the `smoke` job runs on a pull request, so a shape deleted or
left unarmed would surface only on a release. It folds the driver's line
continuations and EVALUATES each `hostile_boot` call with the function
replaced by a recorder, so it reads the real argument lists rather than
grepping for them.

**The read-only recipe is `--read-only --tmpfs /tmp`, and nothing more.**
Naked, the boot dies on `mktemp: : Read-only file system` before it
reaches the secret bootstrap. `/app/tmp` is deliberately absent: the
release writes nothing under `/app`, which is the same fact the
empty-container-layer probe reports from the other side.

What it deliberately does NOT cover: one architecture (whatever the host
runs — the arm64 leg of the manifest is proven by the build, not here);
no IRC at all (no upstream connect, SASL or scrollback — that is
`scripts/integration.sh`'s job, against the SOURCE image); no TLS front
door or real `PHX_HOST`; and the `update` verb (only `install` plus a
bare-run restart).

⚠️ **Nothing in this job runs on a pull request.** `release.yml` fires on
a `v*` tag push and on `workflow_dispatch`, so a probe added here is
first executed by the release itself — which is how #1951's rotted
pattern came to fail the release runs of both v1.5.0 and v1.5.1. The
standing mitigation is bats over the LOGIC at PR time:
`test/infra/release_upgrade_probe_test.bats` (the previous-tag resolver
and the wiring that feeds it) and `test/infra/release_image_credits_test.bats`
(probe 5's oracle). Adding a probe here means adding its PR-time half
there.

## The e2e stack

`scripts/integration.sh` orchestrates an all-in-one docker compose
stack (`cicchetto/e2e/compose.yaml`):

* **azzurra-testnet** (git submodule at `cicchetto/e2e/infra/`): hub + leaf-v4 + leaf-v6 + services. Bahamut IRCd + Anope-shape services so CAP/SASL/NickServ behave like real Azzurra. Note `cicchetto/` itself is **not** a submodule — it is a plain subdirectory of this repo; `.gitmodules` lists only `cicchetto/e2e/infra`, `vendor/bats-core` and `frontends/shottino/vendor/libdatachannel`.
* **solanum-test2** (`cicchetto/e2e/infra-solanum/`, #221): a standalone **solanum** ircd — the ircd Libera.Chat runs — backing the second network `azzurra2`. Replaced the second bahamut so integration tests exercise grappa's parser against the real Libera-shaped WHOIS/usermode/WHO-mask surface, not a bahamut mock. Plaintext-only (grappa dials `--no-tls`), standalone (no S2S), built from the solanum tree via meson (pin with `SOLANUM_REF`, default `main`). Keeps the `bahamut-test2` docker-network alias so the azzurra2 seed + the #211 multi-network specs resolve the same hostname unchanged.
* **grappa-e2e-seeder** (oneshot): runs `mix ecto.create` + `ecto.migrate`, then seeds the built-in theme gallery, **ten users**, **four** network binds, 200 scrollback lines on `#bofh` (sender `seed-bot`, on `vjt`'s bind), the three visitor-enabled networks (`azzurra`, `azzurra2`, `azzurra3`) + their servers, and a `bahamut-test` user-cap bump to 10. Bound: `vjt`, `m9b-test`, `m9b-victim` → `bahamut-test`; `wiz-test` → `azzurra-reg` (#349's registration wizard). **Bindless on purpose:** `admin-vjt` (created, then promoted `is_admin` by a `mix run`), `i498-user`, `flood-victim`, `fresh405`, `accr481`, `mute1038` — each of those specs either accretes a network at runtime or asserts the empty-networks state. **That zero-bind property is load-bearing for the readiness gate:** `loginAs` waits on the per-network header (`.sidebar-network-header` desktop / `.bottom-bar-network-header` mobile), which an account with no credential never renders — hence the `noNetworks: true` opt-in, which waits on `.home-pane-registered` instead. Take the default branch on one of the six and you get a 10 s `SHELL_READY_TIMEOUT_MS` timeout rather than a signal. Idempotent at clean-volume time only — re-seeding a non-fresh volume fails on duplicate user rows.
* **grappa-test**: the bouncer, dev image, source bind-mounted, points at `bahamut-test:6667`.
* **cicchetto-build-test** (oneshot): `bun install --frozen-lockfile && bun run build` into bind-mounted `runtime/e2e/cicchetto-dist/`.
* **nginx-test**: a DUMB reverse proxy (`cicchetto/e2e/nginx-test.conf`) that terminates TLS on :443 (so the cic SW + Push get a secure context) and forwards everything to grappa-test:4000. Since #485 it serves nothing itself — grappa-test self-serves the SPA + static + PWA manifest and emits the security headers (`GrappaWeb.Plugs.SecurityHeaders`). It shares the substrate-agnostic proxy snippet (`infra/snippets/locations-api.conf`) with native Linux (`infra/linux/nginx.conf`) + the AWS box (`infra/cloud/first-boot.sh` fetches it), so the CSP + Range parity specs exercise the REAL prod header surface through the proxy. The m42 jail is NOT in that set any more — its nginx was deleted and the host vhost proxies straight to the BEAM.
* **playwright-runner**: official Playwright base, runs `npx playwright test` against `https://nginx-test` from inside the docker network.

Cold bring-up: ~30s, suite ~3 min — both wall-clock figures inherited
from an earlier run, not re-measured.

**Do not quote a suite size from this file — take it from the tool.**
`scripts/integration.sh --list` prints `Total: N tests in M files` plus
one `[project] › file:line › title` line per collected test, which is
the only count that reflects the loops (7 spec files build cases inside
one, so a static `test(` census reads low) and the only one that splits
by project. A static census answers a different question and every
figure ever written down here has rotted within days.

The three Playwright projects do **not** partition the suite any more
(issue 1878). Each tag is an opt-in to ONE project and a spec may carry
both:

| tag in the title | project it opts into |
|---|---|
| `@webkit` | `webkit-iphone-15` (`devices["iPhone 15"]`) |
| `@touch` | `chromium-pixel-touch` (`devices["Pixel 7"]`) |
| both | both — the mobile suite's default since issue 1878 |
| neither | `chromium` (`devices["Desktop Chrome"]`), by `grepInvert` |

So `--grep @webkit` still collects exactly the set it always did: the
widening ADDED `@touch`, it did not move `@webkit`. Eight entries in
seven files stay `@webkit`-only because they are iOS-bound by
construction — six assert `html.is-ios` is present, two ride
`navigator.standalone`.

E2E test outputs land in `cicchetto/e2e/test-results/` (failure
artifacts: screenshot, video, trace.zip) and
`cicchetto/e2e/playwright-report/`. Open a trace with
`npx playwright show-trace <path>/trace.zip`.

**A trace's screencast metadata lies about frame size.** Unzipped,
`0-trace.trace` declares the screencast at the DEVICE resolution
(e.g. `1179x1977` for `webkit-iphone-15`) while the JPEGs it points at
are written at the CSS resolution (`391x657`) — off by the device pixel
ratio, and off in the direction that makes a measured pixel look 3×
further along than it is. Measuring a frame against the declared size
flips the conclusion, which is how the #1050 diagnosis went the wrong
way once. Run `sips -g pixelWidth -g pixelHeight <frame>.jpeg` and scale
against THAT before turning a frame pixel into a CSS px.

Those are the BROWSER half. On a non-zero exit `scripts/integration.sh`
also dumps one log file per container to `cicchetto/e2e/container-logs/`
(#702), from inside its EXIT trap — before the tear-down in that same
trap destroys the containers. The service set is derived from
`docker compose ps`, so a service added later is covered without editing
anything. Failure-only: a green run writes nothing. The `integration`
workflow uploads the directory as the `container-logs-shard-<N>`
artifact alongside the trace + report, so a CI-only red can be read from
the server side too instead of stopping at the browser. The `-shard-<N>`
suffix names which of the four stacks it came from — a red in shard 3
carries no evidence about the other three, which is precisely why
`fail-fast` is off and the other three still run.

**Per-spec subject (#1078).** Every spec gets its OWN throwaway user
rather than sharing the seeded `vjt`: the `_specSubject` `auto: true`
fixture (`cicchetto/e2e/fixtures/test.ts`, alongside `_cspGuard` and
`_unrouteGuard`) calls `provisionSpecSubject`
(`cicchetto/e2e/fixtures/specSubject.ts`) → `POST /admin/test/subject`
before the test and `teardownSpecSubject` → `DELETE
/admin/test/subject/:name` after it. The name is `s<first 8 hex of
sha1(titlePath)>` — derived from the test's title, not a counter, so
`--grep` and the full suite provision the same name and a failure log
points back at something. The subject is bound to `bahamut-test`,
autojoins `#spec-w<TEST_PARALLEL_INDEX>` and gets 200 scrollback lines
from `seed-bot`; a teardown whose subject is already gone throws rather
than passing quietly. Both endpoints live in a scope compile-gated to
`:dev`/`:test` (the module + route literally do not exist in the prod
release).

`POST /admin/test/reset-subject` — the older restore-`vjt`-to-baseline
door — is still routed and still called EXPLICITLY by 9 specs via
`resetSubject` (`fixtures/grappaApi.ts`); the router comment says it
goes when the last of them does. It is no longer what runs
automatically after every test. Cascades therefore come from state
outside a per-spec subject's lifetime: the seeded users, the shared
worker channel, testnet-side IRC state.

## Triaging a failing e2e: cascade vs flake vs real bug

**Iron rule:** when one or more e2e specs fail in CI or in a full local
run, re-run each failing spec **in isolation 3 times** before doing
anything else.

```bash
scripts/integration.sh --project chromium --grep "<failing spec>" --repeat-each 3
```

⚠️ **Sharding changed what "upstream spec" means (#1519).** A cascade is
state left behind by a spec that ran EARLIER ON THE SAME STACK, and each
of the four shards is now its own stack with its own quarter of the
roster. So the set of specs that can pollute a given one is a quarter of
what it was, and a cascade that used to reproduce can stop reproducing —
or start — because the two specs landed in different shards. Reproduce
CI's grouping with `--shard=<N>/4` before concluding anything about
order; a plain full local run is a fifth grouping, not the one that
failed. The split is by (project, file) group and it is stable for a
given roster: measured on `bb65f73b`, no file is split across shards
within a project.

The decision tree:

```
1. 3/3 ✓ iso  →  CASCADE (test-order state pollution from an upstream spec).
                  Filed as a follow-up bucket. DO NOT change production code.
                  See feedback_cascade_not_load + feedback_ci_cascade_rotating_set.

2. some ✘ + some ✓ →  FLAKE (race condition in the spec itself, OR a real
                       race in production).
                       - If the spec measures geometry / timing without a
                         poll-based wait, the spec is wrong: replace one-shot
                         `expect(x).toBe(y)` with `expect.poll(() => x).toBe(y)`.
                       - If production has a genuine race, fix prod with the
                         smallest possible change.
                       See feedback_recurring_e2e_not_flake.

3. 3/3 ✘ iso →  REAL REGRESSION. Investigate.
                Run `systematic-debugging` skill (Phase 1 root cause first,
                no fixes without it). Read the Playwright trace +
                screenshot + error-context.md in test-results/ before
                touching code.
                🔴 EXCEPT when the run printed a #1584 cold-start
                violation: an iso-rerun is the MOST first-in-project a
                spec can be, so for a boot-timing-sensitive spec it
                manufactures the red it is supposed to be diagnosing.
                Read the next section before believing branch 3.
```

**Common cascade signatures:**

* Same spec set fails across N runs but the SET ROTATES (run A fails
  X+Y, run B fails Y+Z, run C fails X+Z). Test-order state pollution
  by a single upstream poisoner whose damage is non-deterministic.
* Test passes 3/3 iso but fails after specs N-1, N-2, ... in the full
  suite. Bisect the spec roster: `scripts/integration.sh
  --project chromium --grep "<first half>|<failing spec>"` to find the
  offending upstream spec.
* Common poisoners: specs that mutate shared state on the seeded `vjt`
  user (advance read-cursor past head, change autojoin set, leave
  parked channel rows around).

**Common spec flake patterns:**

* boundingBox / scrollTop / clientHeight measured BEFORE the
  signal-driven effect that sets the relevant CSS property fires.
  Fix: `expect.poll(() => page.evaluate(() => ...)).toBeLessThanOrEqual(N)`.
* `await expect(locator).toBeVisible()` without scoping to one
  surface, picks up state from a sibling element re-rendered by
  unrelated traffic.
* Race between `selectChannel(ch, { ownNick })` (waits for JOIN
  scrollback line) and `windowStateByChannel[key] === "joined"`
  (waits for the typed `kind: "joined"` broadcast — separate event).
  If asserting on member-list-mounted state, wait on
  `.shell-members .members-pane` visibility, not the JOIN line.
* Sidebar / bottom-bar locators matched by `hasText` substring instead
  of exact text resolve to the WRONG row when window names collide
  (`#bofh` ⊂ `#bofh-test`, `peer` ⊂ `peer2`). Match exact text — a
  regex anchor like `/^#bofh$/`, not a substring.

**Never** `gh run rerun --failed`. First run IS the truth — see
`feedback_no_ci_retries_on_first_failure`. Reproduce locally with
`--repeat-each` instead.

## The cold-start census: position in the project is an INPUT (#1584)

`workers: 1`, `fullyParallel: false`, two projects — so **exactly one
test per worker pays the browser launch**, and every later test in that
worker runs against an already-running browser. Which test that is comes
from filename sort order plus *which files the invocation collected*, so
**it changes when you scope a run and it changes when somebody adds an
earlier-sorting spec**, with no edit to the affected spec and no line in
any diff pointing at it.

Measured on #1543: the `@webkit` arm of
`issue310-scroll-to-bottom-btn-cursor.spec.ts` is red 4/4 in that seat
and green 3/3 behind any other `@webkit` test — and a bare open with no
assertions is red in the same seat. In the full suite it passes, dozens
of files deep.

**Every run now prints the value of that input**, green runs included:

```
#1584 cold-start census — the first test each Playwright worker began.
  webkit-iphone-15 / worker 0: bug7-ios-own-msg-visible.spec.ts > ... [undeclared]
```

Read it before reading a result you are about to act on. If your spec is
NOT in that list, it ran warm.

**More rows than projects means workers were restarted.** Playwright
discards a worker after a failed test, so **every red mints a fresh cold
seat for whatever ran next** — measured on the 759-test suite, 4 failures
turned the expected 2 cold seats into 6, and in each case the spec that
inherited the seat was simply the next one in the roster. That is the
cascade mechanism the tree above calls "state pollution", with a second
carrier nobody had named: not shared state, but a cold browser.

**Two tags let a spec declare which side it needs.** Both come from
`e2e/reporters/coldStartLedger.ts` — import the constant, never retype
the string — and both are declared through Playwright's `{ tag }`
option so the title stays greppable:

| tag | means | the run FAILS when |
|---|---|---|
| `@warmstart` | only meaningful behind another test | the invocation promoted it to its worker's head |
| `@coldstart` | only exercised on the worker's first test | anything preceded it in that worker |

The failure is a **run-level** red printed by the reporter, not a test
red: the offending test may well be green, and that green is the
problem. Nothing above the violation block is a product verdict.

A `@warmstart` spec therefore **cannot be run alone** — that is the
point, not a limitation to work around. Run it behind another spec of
the same project (`scripts/integration.sh --project=webkit-iphone-15
tests/bug7-ios-own-msg-visible.spec.ts tests/<yours>.spec.ts`) or in the
full suite. `--repeat-each` does not help: every repeat sits in the same
promoted seat.

🔴 **`@coldstart` cannot be satisfied at CI's position, and that is a
documented limit, not an oversight.** With `workers: 1` only the roster's
first test in each project holds a cold seat, so any spec that genuinely
needs one — anywhere but position 1 — makes the full suite fail by
declaration. **No spec carries the tag today** and none should acquire
one without first moving the contract somewhere the seat is not an
input: for the #1543 case that is a `vitest` pin over the component,
which is what that issue itself concluded. The tag exists so the claim
can be *stated and checked* rather than assumed, and so a run that
believes it has cold coverage finds out it does not.

(The seats a failure mints are not an escape hatch either: they are
minted by whichever test happens to be next after a red, so they are
not a position anybody can ask for.)

Do **not** tag a spec on a hunch. A declaration is a claim that the spec
was measured on both sides of the input; an unmeasured one is a guess
wearing a gate's clothes, and it will red somebody else's run.

## The cic gate's biome is NOT the one in `node_modules/.bin` (#1532)

**Measured 2026-08-20, in the main checkout and in every worktree at
once** (they all clone `node_modules` from the same source, so the drift
propagates):

```
cicchetto/node_modules/.bin/biome --version   ->  2.4.13
cicchetto/package.json "@biomejs/biome"       ->  2.5.8
```

On the same clean tree, `./node_modules/.bin/biome check
--max-diagnostics=none` reported **7 errors** and `scripts/bun.sh run
check` reported **0**. Two different binaries, two different verdicts.
`cicchetto/scripts/check.ts` resolves the pinned version through bun and
says so in its own comment — *"#1571 measured a `node_modules` whose
biome was three minor versions behind"*; the `lock drift` stage exists
for this family and passes anyway, because the `.bin` shim is not what
it compares.

**So the oracle for any biome number is `scripts/bun.sh run check`, run
from the ROOT of the worktree — never the binary path.** A count taken
from `.bin` is not comparable with the gate's, nor with another
worktree's. When two runs disagree, check `--version` before you go
looking for the cause in the code: the tree is usually innocent.

Two follow-on tells from the same incident:

- **The gate's biome reports lint and formatter separately, and the
  errors are the `×` lines.** The `path:line lint/rule` headers above
  them are frequently WARNINGS in files you never touched; reading those
  as the failure sends you hunting a `_build`-style contamination that
  is not there. Scroll to `×` and read what follows it.
- **A prose edit that LENGTHENS a token can redden the formatter.**
  #1532 replaced `#bofh` with `#spec-wN` (+3 characters) and pushed
  exactly two lines past the 100-column `lineWidth`. The fix is to paste
  the formatter's own printed output, not to shorten the sentence so it
  fits.

## Five e2e gate traps that fake a green (or a red)

These five each make a broken run *look* fine — or a fine run look
broken. All bite the **local e2e loop** specifically; each was paid for
the hard way on 2026-07-27.

1. **`KEEP_STACK=1` reuses the OLD cic bundle — your fix isn't in it.**
   The e2e stack serves a **pre-built** dist (`runtime/e2e/cicchetto-dist/`,
   written once by the `cicchetto-build-test` oneshot as
   `bun run build`), NOT the live `cicchetto/src`. A cic source fix is
   therefore invisible until that bundle is rebuilt. `KEEP_STACK=1` skips
   tear-down AND the rebuild, so every rerun keeps exercising the
   **stale** dist and the fix looks dead. After ANY cic edit, drop
   `KEEP_STACK` (or otherwise force the `cicchetto-build-test` oneshot to
   re-run) so the served bundle contains your change. The tell: the
   failing assertion is byte-identical across reruns even though you
   changed the source. Same class as `feedback_hot_reload_bypasses_cic_bundle`
   (a BEAM reload never rebuilds cic either).

2. **`--repeat-each N` runs on ONE persistent stack — churn accumulates
   upstream.** `--repeat-each` does not get a fresh testnet per
   iteration; all N iterations share the single booted stack (one
   `integration.sh` invocation = one `testnet up` … `down`). Reconnect /
   session churn piles up across iterations and can knock over a spec
   **earlier in the roster** than the one you are bisecting — so you
   "reproduce" a failure that is really your own rerun pollution, not the
   bug under investigation. When `--repeat-each` starts failing a
   *different* spec than your target, tear the stack down and re-run
   clean before trusting the result. See `feedback_recurring_e2e_not_flake`
   + `feedback_cascade_poisoner_pattern`.

3. **Read the Playwright SUMMARY, never the exit code — and run the long
   gates DETACHED.** A Playwright run exited **rc 0 with a red test**
   today: the process return code is not a truthful pass/fail signal.
   Gate LANDED on the parsed summary line (`N passed`, `M failed`), never
   on `$?`. Twin rule for the long gates (`integration.sh`,
   `check.sh`): run them **detached** — `nohup … &` then `disown`, from
   the **worktree ROOT** — and read the log. A foreground long gate can
   be reaped by the harness mid-run, and the reap looks exactly like
   infra death; the tell is a **missing rc / no summary line** (the run
   was killed), NOT a red result. Sibling of
   `feedback_bg_task_exit_code_masked_by_chain` (an `exit 0` that is
   really a trailing `echo`); evidence bar is `feedback_landed_claim_evidence`.

4. **`--project <one>` is NOT the ship gate — it drops every spec the
   other two projects carry.** `chromium` never collects a tagged spec
   at all (`grepInvert`), and since issue 1878 the two touch projects
   overlap heavily rather than dividing the mobile specs between them,
   so no single project is a superset of any other. `--project` is an
   **iso-rerun tool**, not a green light.

   Before claiming a green e2e, **reconcile the collected COUNT against
   a baseline you took the same way** — `scripts/integration.sh --list`
   on the base ref, then on yours. Do not carry a number in from this
   file or from an older report: the totals move whenever a spec file
   lands. "N ≥ 1 collected" is a smoke check that Playwright found
   *something*, NOT a check that it collected the *right* set. See
   `feedback_e2e_user_class_parity_matrix` +
   `feedback_playwright_webkit_not_ios_scroll`.

   🔴 And do not read `chromium-pixel-touch` as "Android coverage". A
   Pixel device descriptor is chromium with `isMobile` + `hasTouch` — not
   an Android WebView, not Firefox Android. It covers the #1869 family
   (behaviour gated on `html.is-ios`, which is absent off Safari). It
   would not have caught #717: Playwright's firefox has no touch
   emulation, so Gecko is unreachable from this harness.

5. **A fresh worktree's `cicchetto/e2e/infra` submodule is EMPTY — and
   the repair everyone reaches for (rsync) POISONS git.** Worktrees
   don't inherit submodule checkouts, so `cicchetto/e2e/infra` is empty
   on first `up`. The tell is an abort **during submodule init**: no
   tests run, no summary, exit 1, and a log tail naming
   `azzurra-testnet.git`. That is an INFRA bootstrap failure, **not a
   test red** — triaging it as a regression sends you hunting something
   that does not exist.

   **The scripts already handle it.** `scripts/testnet.sh` guards on
   `[ ! -d "$E2E_DIR/infra/bahamut" ]` and auto-inits inside that block;
   `scripts/bats.sh` does the same for `vendor/bats-core`. (Cited by the
   guard's own text, not by line number — the numbers this paragraph
   used to carry were all three stale.) Both pass
   `-c protocol.file.allow=always` (#592, PR #616, merged 2026-08-01),
   which is REQUIRED and not cosmetic: a worktree clones the submodule
   from the superproject's **local module store** over `file://`, and
   the CVE-2022-39253 mitigation blocks that transport by default. The
   clone never touches the network, so **SSH is not involved and nothing
   hangs**. Measured on a genuinely fresh worktree at `4f92701d`:
   offline, rc 0, seconds. The manual equivalent, from the worktree
   ROOT:

   ```bash
   git -c protocol.file.allow=always submodule update --init cicchetto/e2e/infra
   ```

   `git submodule status` says which state you are in: a **leading
   space** = initialized, a leading `-` = still uninit.

   ⛔ **Do NOT `rsync` the checked-out submodule from the main
   checkout** (this runbook advised exactly that until 2026-08-04; it
   was wrong). rsync copies main's `.git` **pointer file**, whose
   *relative* gitdir `../../../.git/modules/cicchetto/e2e/infra`
   resolves to `<worktree>/.git/modules/…` — but a linked worktree's
   `.git` is a **file**, not a directory, so that path is literally `Not
   a directory`. Every superproject git command then dies `fatal: not a
   git repository`, exit 128, **including plain `git status`**. A
   worktree's real pointer targets its OWN module dir
   (`.git/worktrees/<name>/modules/cicchetto/e2e/infra`) — a different
   path entirely, so main's pointer can never be right here. The testnet
   still runs; only git is poisoned. And `submodule update --init`
   **cannot repair it** ("could not get a repository handle") — it only
   works on an EMPTY infra dir. **So: init FIRST, never
   rsync-then-init.**

   Already in the hole? `git status --ignore-submodules=all` reads clean
   at rc 0, and `git add` + `git commit` both work — the breakage is
   cosmetic for committing your own files, so you can still ship. Do NOT
   `rm` the pointer (leaves the submodule detached) and do NOT
   hand-write an absolute `gitdir:`. Escalate rather than improvise
   git-state surgery.

## Three traps that fake a green: the real network twice, and a pipe (#1741)

All three were paid for on 2026-08-24. The first two are one defect a
storey apart — a test that believes it has silenced the network and is
talking to it. The third is how a red suite gets *read* as green.

### 1. e2e: `page.route` does not intercept a `fetch()` once the service worker has claimed the page

cic ships a Workbox service worker (`VitePWA`, `strategies:
"injectManifest"`, `registerType: "autoUpdate"` — see
`cicchetto/vite.config.ts`), and Playwright does not intercept what
passes through one. A `page.route` on a third-party origin can be
installed, look right, and never fire.

**Measured, not deduced.** `issue1702-media-session-metadata.spec.ts`
with the SomaFM feed on `page.route` reached the real `api.somafm.com`,
and the lock-screen metadata came back naming *"Kaya Project — Desert
Phase (Hibernation Remix)"* — a track that was genuinely on the air —
instead of the canned one the spec had seeded.

🔴 **It is a RACE, not a constant, and that is why nobody had caught
it.** The worker intercepts only once it has CLAIMED the page:
`cicchetto/src/service-worker.ts` calls `skipWaiting()` on `install` and
`clients.claim()` on `activate`, so a freshly-opened page starts
*uncontrolled* and becomes controlled a moment later. A spec that
touches a third party EARLY is intercepted fine —
`issue1695-somafm-connect-src-perimeter.spec.ts` fetches straight after
`page.goto("/login")` and stays honest. `issue1702` runs after a login,
a channel select and a rail interaction, and does not. Same API, same
origin, opposite answer, decided by position within the spec. **So a
green here is not evidence the route fired**: a spec that grew a few
steps at the front can start reaching the network without a single line
of its interception changing.

**The cure: stub `window.fetch` in `addInitScript`, above the worker.**
An init script runs before any page script, and `window` is never
collectible (unlike a patch written on a platform sub-object — see the
`navigator.mediaSession` measurement in DESIGN_NOTES 2026-08-24), so the
seam holds for the whole spec and the request never leaves the renderer.
Pass everything you did not seed through to the saved real `fetch`, so
cic's own API traffic is untouched:

```ts
await page.addInitScript((seed) => {
  const realFetch = window.fetch.bind(window);
  window.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
    const url =
      typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
    if (!url.startsWith(seed.prefix)) return realFetch(input, init);
    return new Response(JSON.stringify(seed.body), {
      status: 200,
      headers: { "content-type": "application/json" },
    });
  };
}, { prefix: SONGS_PREFIX, body: { /* … */ } });
```

⛔ **`serviceWorkers: "block"` was tried and REJECTED.** It does stop
the escape, and it buys a worse test: cic then honestly raises *"Service
worker registration failed — Offline mode and push notifications are
unavailable"*, whose banner both intercepts the rail tap and means the
spec is exercising a **degraded app**. Stubbing at the app's own
boundary keeps the worker real and still spends nothing on the network.

**Scope, stated rather than generalised.** What was measured is the
`fetch()`. That same spec keeps the `<audio>` stream and the `<img>`
logos on `page.route` and passes — consistent with a media load and an
image being exempt, but **not establishing it**, because neither
assertion reads those bytes (the artwork check reads the mime off the
logo URL, not off the response). #682's stream intercept working is
precisely what hid this for as long as it did. So the rule is not
"abandon `page.route`", it is: **if an assertion reads the CONTENT of a
third-party `fetch()`, stub `window.fetch`** — and if it reads the
content of anything else third-party, prove the route fired rather than
assuming it.

### 2. vitest: the same defect one storey down (#1701)

A unit test can reach the real network too, and the sandbox will hide
it. `AudioMiniPlayer.test.tsx` was green locally — this sandbox has no
network — and red in CI, where it does: expected the stubbed *"Trestal —
A Land Unknown"*, received *"Alex Cortiz — Paluka days"*.

**The call was not in the test that went red, and that is the general
lesson.** `tunedStation()` is DERIVED, not declared — `radio.ts` matches
`activeAudio()?.href` against the curated table — so two *transport*
tests that call `playAudio(…groovesalad…)`, neither of them about the
feed, tune Groove Salad as far as the rest of the app is concerned,
`nowPlaying.ts`'s effect polls `api.somafm.com` immediately, and the
answer is still in flight when the feed test runs. Grep your own test
body for the URL and you will find nothing.

**TWO defects, two fixes, each measured on its own** (unfixed → red;
barrier fix ALONE → red 3/3; both → green, and green with a competing
answer present):

* an **offline `fetch`** installed in `beforeEach` for every test in the
  file — `vi.stubGlobal("fetch", vi.fn().mockRejectedValue(…))`.
  Rejecting rather than answering `ok: false`: both leave the state
  null, and "there is no network here" is the honest model. A test that
  WANTS a feed overrides it explicitly;
* the **barrier keyed on the stubbed TEXT**, not on the element:
  `toHaveTextContent(TRACK)` instead of `toBeInTheDocument()`. Any answer
  at all mounts the span, so a presence barrier returns on whichever read
  landed first and hands the caller a row whose provenance it never
  checked.

Silencing the network alone would have left a barrier that does not
establish the state the test asks it for — the same class as the #753
repair on `ws_presence_test`. **A barrier must wait for the value the
test seeded, not for the shape that value happens to arrive in.**

### 3. `| tail -N` on a gate script eats the verdict AND the exit code

Two independent failures in one pipe, and both were paid for on
`scripts/integration.sh … | tail -60`.

**The exit code.** A pipeline's status is its LAST command's, and
neither shell here sets `pipefail` by default. Measured:

```
zsh  -c 'false | tail -60 >/dev/null; echo $?'   → 0
bash -c 'false | tail -60 >/dev/null; echo $?'   → 0
zsh  -c 'false >/tmp/x 2>&1; echo $?'            → 1
```

So a failed suite read through that pipe reports `0`. The script is not
the liar: `integration.sh` runs `set -euo pipefail` and propagates the
status of its final `docker compose run --rm … playwright-runner`. The
pipe is what throws it away, and this holds for **any** trailing pipe on
a gate script — `| grep`, `| head`, `| tee` included.

**The verdict.** `tail -N` keeps the last N lines, and in
`integration.sh` those are the wrong ones: the `EXIT` trap tears the
stack down **after** the suite, so docker's `Removing` / `Removed` lines
print after Playwright's summary. Measured on two real full-suite logs
from that day:

| run | total lines | summary at | lines AFTER the summary |
|---|---|---|---|
| e2e full (#1702) | 4579 | 4463 | 116 |
| integration (#1675) | 4916 | 4796 | 120 |

A `tail -60` window therefore holds nothing but teardown. **Do not
"fix" this by raising N** — the gap is however many networks and volumes
docker happens to print, so there is no constant to tune against.

**The rule: redirect to a FILE, read the file, and take the status from
the script rather than from a pipe.** Same shape trap 3 above already
asks for (detached + read the log), and the RC stamp survives it:

```bash
{ scripts/integration.sh; echo "RC=$?"; } >/tmp/w1-<issue>-integration.log 2>&1 &
disown
# later — grep the file, never a pipe on the run itself
grep -nE '[0-9]+ (passed|failed|flaky)' /tmp/w1-<issue>-integration.log | tail -5
```

The stamped `RC=` answers "did the run FINISH" — a **missing** one means
the process was reaped, which is infra death and not a red. It does not
answer "did the suite pass": that is still the parsed summary line, per
trap 3 above, which was measured exiting rc 0 with a red test.

## Writing a bats assertion: never a bare `!` (#745)

Bash suppresses `errexit` for a command whose status is inverted with
`!`, and a bats body runs under `set -e`. So this assertion is a no-op
unless it happens to be the last line of the test:

```bash
! grep -q "should not be here" "$LOG"     # DEAD mid-test — reports ok
```

The same applies anywhere a command can begin, not just at the start of a
line: `a && ! b`, `a; ! b`, `a || ! b` and `{ ! b; }` are equally dead.

Measured on the vendored bats 1.9.0: a mid-test `! true` reports `ok`;
the identical line written last reports `not ok`. It cost the suites 23
assertions that could not fail and 57 more that were live only by the
accident of line order.

Use `refute` (`test/bats_helpers.bash`, `load ../bats_helpers`). A
function call is an ordinary command, so errexit applies anywhere in the
body, and it prints what unexpectedly succeeded:

```bash
refute grep -q "should not be here" "$LOG"
refute grep -q 'partial-release' <<<"$output"   # was a pipeline
```

`test/scripts/bats_assertion_style_test.bats` fails the gate if a bare
one reappears in any of those positions. `if ! cmd`, `while ! cmd` and `[ ! -f x ]` are all fine
and are not flagged — the first two are condition contexts, and in the
third the `!` belongs to the test builtin, whose own non-zero return
still trips errexit.

## Test isolation: the global `max_cases: 1` lane

`config :ex_unit, max_cases: 1` in `config/test.exs` is **load-bearing**
for the singleton-class modules (`Grappa.Session.Backoff`,
`Grappa.Admission.NetworkCircuit`, `Grappa.WSPresence`,
`Grappa.AdminEvents`, `GrappaWeb.Admin.AdminChannel`, anything that
spawns supervised pids).

Any new test that touches a singleton-class module **MUST** be
`async: false` AND respect `max_cases: 1`. New singletons MUST add a
`## Test isolation` moduledoc explaining why.

Before adding `config :ex_unit, KEY:` ANYTHING: grep `test/test_helper.exs`
for `ExUnit.start(...)` opts — opts there silently override config. See
`feedback_exunit_start_overrides_config`.

## Running two gates at once: `GRAPPA_CACHE_ID` (#1263)

`_build`, `deps` and `priv/plts` are shared by every worktree on a host
(`scripts/_lib.sh` resolves `REPO_ROOT` through `--git-common-dir`), so
two concurrent `mix` runs contaminate each other — the class where a red
names a file your branch never touched. Prefix a gate with a cache id and
it gets its own triplet, plus a matching `MIX_TEST_PARTITION` so the two
runs do not share `runtime/grappa_test.db`:

```sh
GRAPPA_CACHE_ID=w2 scripts/mix.sh deps.get   # once per id — a fresh id is cold
GRAPPA_CACHE_ID=w2 scripts/check.sh
```

Unset, everything behaves exactly as before. Full operator notes, the
first-run cost and what the knob does **not** isolate (the docker stack,
which has its own knob, below) are in `docs/OPERATIONS.md`.

## Running the e2e on N stacks at once: `--stacks N`

```sh
scripts/integration.sh --stacks 3                  # whole suite, 3 shards, 3 stacks
scripts/integration.sh --stacks 3 --grep "UX-6"    # extra args reach every shard
```

The suite runs on ONE Playwright worker by design (`workers: 1`: the
specs share one testnet and one seed), so a single stack is the whole
cost. `--stacks N` (2-9, FIRST argument) starts N copies of the script as
`--shard=k/N`, each on stack `E2E_STACK=k`, which `e2e_stack_env` in
`scripts/_lib.sh` turns into:

| | single stack (unset) | stack k |
|---|---|---|
| compose project | `grappa-e2e` | `grappa-e2e-k` |
| testnet block (`TESTNET_NET`) | `172.30` | `10.(230+k)` |
| grappa runtime + cic bundle | `runtime/e2e/` | `runtime/e2e/stack-k/` |
| Playwright results, report, container logs | `cicchetto/e2e/` | `cicchetto/e2e/stacks/k/` |
| runner container | `e2e-runner` | `e2e-runner-k` |

Stack k's whole output is `cicchetto/e2e/stacks/k/run.log`; the parent
prints one line per stack and exits nonzero if any shard failed.

* **The bring-ups take turns, the runs overlap.** Every stack binds the
  same repo as `/app` and writes `_build` and `cicchetto/node_modules`
  while it boots, so the boots serialise under one `flock`
  (`runtime/e2e/stacks.lock`). Expect stack N to start testing a few
  minutes after stack 1.
* **The testnet's static IPs are load-bearing** (bahamut's C/N lines,
  leaf6's `HUB_IP`), which is why each stack gets its own address block
  rather than dropping them: `cicchetto/e2e/infra/compose.yaml` reads
  `TESTNET_NET`/`TESTNET_NET6`.
* **CI does not use it**: one shard per job, one stack per job, as before.
* Two runs in DIFFERENT worktrees can also coexist by hand, as long as
  each picks a different `E2E_STACK`.

## Test-class gotchas (memory pointers)

These bite during cluster work; check the memory before re-investigating.

* **Minifier mangles identifiers** (`feedback_minifier_mangles_identifiers`) — never verify a cic bundle ships your source change by grepping the minified output for an identifier name. esbuild/vite mangle locals to one letter. Verify via: (a) bundle hash change, (b) sourcemap `sourcesContent` grep, (c) inserting a literal string sentinel that survives minification.
* **Dialyzer PLT staleness** (`feedback_dialyzer_plt_staleness`) — multi-session cluster work: PLT cache hides latent warnings. Run `scripts/dialyzer.sh` standalone before LANDED.
* **check.sh + uncommitted edits = false-pass trap** (`feedback_check_sh_working_tree_trap`) — auto-fix → unstaged → `check.sh` sees the fix → CI sees HEAD without the fix. Verify `git diff --quiet HEAD` after a green check.
* **Bind-mount shadows image-baked artifacts** (`feedback_bind_mount_shadows_image`) — `./:/app` overlays the image's pre-baked `_build`/`deps`. First boot in a fresh container does `mix deps.get` + cold compile.
* **Named volume + UID-drop = root-owned init trap** (`feedback_named_volume_uid_trap`) — fresh named volume is root:root; container `user:` drop hits perm-denied. Use bind-mounts (e2e stack does this for `runtime/e2e/*`).
* **e2e visitor specs must assert members-list presence** (`feedback_e2e_visitor_members_list`) — every visitor / channel-join e2e MUST verify the members list count > 0 AND own nick included post-JOIN. Otherwise a half-failed JOIN ships green.
* **Cicchetto bucket browser smoke** (`feedback_cicchetto_browser_smoke`) — every cic-touching bucket MUST run a real browser smoke at close. jsdom is blind to CSS regressions.
* **UX behavior e2e mandatory** (`feedback_ux_e2e_mandatory`) — every cic UX-behavior change ships with a Playwright e2e. vitest jsdom insufficient.
* **DOM input-event complete set** (`feedback_dom_input_event_complete_set`) — pointerdown does NOT cover wheel rotation per W3C. Audit pointerdown + wheel + touchmove + keydown for input-gate listeners.
* **Bahamut U-line is per-ircd local conf** (`feedback_bahamut_uline_per_ircd`) — `FLAGS_ULINE` requires per-leaf `U:services` line; SVSMODE silently drops at IsULine otherwise. Bites when adding new testnet leaves.
* **Visitor mint e2e 504 from cold-start** (`feedback_visitor_mint_e2e_cold_start`) — `POST /auth/login {identifier: nick}` exceeds `login_probe_timeout_ms` on first IRC connection. Pre-seed at compose time, NOT mint at test time.
* **`docker compose up --wait` fails on oneshot exit** (`feedback_compose_wait_oneshot_exit`) — `--wait` treats oneshot's normal exit as healthcheck fail. Use `compose run --rm` for oneshots.
* **irc-framework emits `close` ONCE; `IrcPeer.disconnect` must not wait for a second one** (PR 2688 F7) — after the first close it strips the transport's listeners, so a second `quit()` closes nothing and fires nothing. Before the fix, a `finally { await peer.disconnect(…) }` after a body disconnect waited for ever and ended in the 150 s test timeout, with no failed assert and nothing after the last passing step in the trace (issue 2656 E1, measured with a node repro against irc-framework 4.14.0). `disconnect` is now idempotent (`e2e/fixtures/peerClose.ts`, pinned by `peerClose.test.ts`): on a peer already closed, by an earlier disconnect or by the server, it resolves at once. Do not reintroduce a raw `client.on("close") + quit()` in a fixture.
* **Static peer NICKs must be per-run-unique** — Bahamut holds a ghosted nick for a linger window after disconnect, so a hard-coded peer nick hits `433 nick in use` on rapid e2e reruns. Generate a fresh nick per run (or per spec) for any peer that connects to the testnet; don't reuse a literal.
* **Drive Solid pointer/touch gestures IN-PAGE, not via `locator.dispatchEvent`** (#172, #123, #79) — Solid delegates `onPointerDown`/`onClick`/`onMouseDown` to a single **document-level** listener, so a synthetic event must bubble to `document` to reach the handler. Playwright's `locator.dispatchEvent("pointerdown", {...})` did NOT trigger the handler (the #172 hold-close gate never fired → the window silently never closed → a `toHaveCount(0)` timeout that looked like a product bug but was a test-driver bug). The working pattern is to construct + dispatch the event INSIDE `page.evaluate` / `locator.evaluate`: `el.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, cancelable: true, pointerId: 1, pointerType: "touch" }))` (see `cicchetto/e2e/fixtures/cicchettoPage.ts` `holdClosePress`/`quickTapClose`, and the `TouchEvent` twin in `issue123-compose-swipe-velocity.spec.ts` `synthSwipe` + `issue79-ios-select-keyboard-open.spec.ts`). For a **hold** gesture whose confirm fires on an in-page `setTimeout` while the pointer is down: dispatch `pointerdown` in-page, then `page.waitForTimeout(> threshold)` on the JS side — do NOT dispatch a trailing `pointerup`, since the confirm has already unmounted the element and a `locator`-level dispatch on it would auto-wait to timeout. `pointerType` MUST be `"touch"`/`"pen"` for a touch-gated gesture — `"mouse"` (the default) takes the instant fast-path and silently skips the gate under test.
* **Playwright cannot drive the on-device soft keyboard** — the `webkit-iphone-15` project has no OS keyboard, so it CANNOT reproduce real iOS keyboard occlusion / scroll physics. A mobile-keyboard spec guarantees the **layout/scroll-anchor CONTRACT**, it does NOT reproduce the device bug (issue #66 was filed against this surface yet was not-reproducible on real iOS + Android — the full `--viewport-height` infra predated the report by a month; the spec landed as a regression guard, see `cicchetto/e2e/tests/issue66-keyboard-overlap.spec.ts`). To **simulate** the keyboard in a spec: stub `window.visualViewport.height` to the shrunk px AND `dispatchEvent(new Event("resize"))` on it — the production `installViewportHeightTracker` resize listener then writes the shrunk `--viewport-height`/`--vh` from the stub, and `ScrollbackPane`'s `scrollToActivation` re-anchor fires off the same event (both facets run as on device). **NEVER** `setProperty("--viewport-height", …)` and THEN dispatch `resize`: the tracker's own listener immediately clobbers the inline var back to the real (full) `vv.height`, silently un-shrinking the viewport mid-test.

## When the test stack itself is broken

* **`vendor/bats-core` not found** → `scripts/bats.sh` auto-inits it. By hand: `git -c protocol.file.allow=always submodule update --init vendor/bats-core` — the flag is REQUIRED in a worktree (see trap 5).
* **`cicchetto/e2e/infra` empty (fresh git worktree — worktrees don't inherit submodules)** → nothing to do: `scripts/testnet.sh` auto-inits it **offline** from the local module store. By hand, from the worktree ROOT: `git -c protocol.file.allow=always submodule update --init cicchetto/e2e/infra`. **Never rsync it from the main checkout** — that poisons superproject git; see trap 5 in "Five e2e gate traps that fake a green (or a red)".
* **`runtime/e2e/{cicchetto-dist,grappa-runtime}` left ROOT-OWNED → next `testnet up` aborts** (symptoms: cicchetto-dist `AccessDenied`, sqlite `database_open_failed`, `"Pool overlaps with other one on this address space"`). A prior run can write these as uid 0 despite the `--user` drop; a plain `rm` can't clear them. Now AUTO-cleaned: `testnet.sh up`/`down` use `e2e_force_rm` (plain rm → non-interactive `sudo` for root-owned survivors; see `scripts/_lib.sh`). No passwordless sudo → it warns and you run `sudo rm -rf runtime/e2e/* cicchetto/e2e/test-results/*` by hand. **`git worktree remove` blocked** by root-owned `cicchetto/e2e/test-results/*` (Playwright writes failure artifacts as root, intentionally kept) → `sudo rm -rf <worktree-dir>` then `git worktree prune`.
* **`services.hub conflicts with imported resource`** (compose config parse) → docker compose is too old for the `include:` + per-service override pattern. Install **v5.0.2** (the CI pin in `.github/workflows/integration.yml`) into `~/.docker/cli-plugins/docker-compose` — user-local, no sudo. Stock distro plugins (e.g. Debian's 2.26.1) reject it.
* **`checking context: no permission to read .../nginx-certs/nginx.key`** (image build) → running e2e as a NON-root user: `nginx-cert-init` writes the key root-owned 0600, and the classic (non-buildx) builder tars the context as the invoking user. Fixed in-repo via `.dockerignore` exclusions (root + `cicchetto/e2e/`); if it recurs, a new build context is pulling in the cert dir — add it to that context's `.dockerignore`. CI builds as root so never hits this.
* **`Exqlite.Connection ... database is locked`** during `scripts/test.sh` → benign log noise from concurrent test teardown; the test still passes. If it ESCALATES to a failure, check `config/test.exs` pool size + `max_cases`.
* **Bundle hash unchanged after a cic source edit** → not a cache bug (almost certainly). Verify via the sourcemap, then check that `tsc --noEmit` didn't silently fail by running `scripts/bun.sh run check` directly. See `feedback_minifier_mangles_identifiers`.
* **`scripts/check.sh` hangs at the bats step in dev shell** → known sandbox-mode interaction; run gates individually for the duration of the session.
* **`scripts/integration.sh` reports oneshot exit as failure** → likely `--wait` on a oneshot service; see `feedback_compose_wait_oneshot_exit`.

## Cross-references

* **CLAUDE.md** — Testing Standards section: rules (what to assert, what NOT to weaken, mock-at-boundaries, property tests). This file is the HOW; CLAUDE.md is the WHY.
* **Script comment headers** — `scripts/<name>.sh` first 30 lines. Authoritative for flags + behavior; this file may lag.
* **`.github/workflows/ci.yml` + `integration.yml`** — what CI actually runs. Identical to local `scripts/check.sh` + `scripts/integration.sh` modulo cache strategies.
* **Memory** — `feedback_*` memories at `/Users/mbarnaba/.claude/projects/-Users-mbarnaba-code-grappa/memory/`. Each gotcha above links to one.
