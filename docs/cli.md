# Command reference

Every `polispec` verb with who may run it. `polispec help` lists what the installed version registers; when this table and `help` disagree, `help` wins and this file is stale.

Authority values:

| Value | Meaning |
| --- | --- |
| agent | An agent may run it. A live project may still judge the call; obey the verdict. |
| agent + yes | An agent may run it only after the user's explicit yes through the question tool. |
| operator | The person named by `polispec.operator`, on a terminal, with a typed phrase. Give the exact command; never run it. |
| sealed operator | The operator authenticated through the protected launcher. A terminal and phrase alone are insufficient. |
| internal | Called by a harness, the launcher or another command. Not run by hand. |

Read-only means no file, ledger, shelf or state write. `--json` is accepted where listed in `polispec help`. `--verbose` traces any run to stderr, and `promote` and `deploy` do so by default on a terminal.

## Inspect

| Verb | Use | Authority | Reads or writes |
| --- | --- | --- | --- |
| `resolve PATH [--layers]` | Which project, environment, layers and digest govern a path | agent | reads |
| `status [PROJECT]` | Project state, packages, findings | agent | reads |
| `doctor` | Runtime, wiring, ledger, shelf, lint, drift and code-enforcer plugin (`code_enforcer_unresolved`, `code_enforcer_version_skew`) findings | agent | reads |
| `explain --harness H < hook.json` | The verdict a real hook payload would get, with exceptions applied | agent | reads, records nothing |
| `explain TOOL INPUT [--cwd DIR] [--json]` | The classified actions, every rule that matched in every layer with file, line, module instance and package, the winner and why, and the `plan` invocation or other lever that would change it; INPUT is the shell command for Bash, else a JSON object of tool input (a bare path for Read, Write and Edit) | agent | reads, records nothing |
| `classify < hook.json` | The actions a payload classifies as | agent | reads |
| `digest [--since 24h]` | Warn and deny counts by rule | agent | reads |
| `incident add --date D --severity near_miss\|minor\|major --summary TEXT [--project ID] [--cause agent\|human\|infrastructure] [--caught-by RULE_ID] [--escaped] [--source TEXT]` | Append one incident to the ledger the asks report reads | agent | appends one line to `incidents.jsonl` |
| `incident list [--since 60d] [--json]` | The incidents recorded in the window, by incident date | agent | reads |
| `asks report [--since 60d] [--json]` | Asks against the `polispec.asks.budget_per_1000` budget, then per rule, tier and project the share that ran, the median and 90th percentile latency and the share settled inside 10 seconds, then the rules to convert (20 or more asks, 95 percent or more ran) and to retire (in the composed layers, no hit in the window). Reads `judgments.jsonl` and `asks.jsonl`; an ask with no settled row after 30 minutes counts as not run. | agent | appends one line to `asks_reports.jsonl` |
| `no-entry index [ID]` | Build the text index of each closed folder | agent | writes keyed hashes in the state home |
| `no-entry status [ID] [--json]` | Files, fingerprints, age, files left out, and sessions that met protected text | agent | reads |
| `no-entry close PATH` | Close a folder to agents at once: put the `.no-agents` marker in it, record it, and build its index | operator, typed phrase | writes the marker, the remembered folder, and the index |
| `no-entry open PATH` | Open a folder that stays closed after its marker was removed | operator, typed phrase | removes the remembered folder |
| `no-entry clear SESSION` | Let a session that met protected text send data out again | operator, typed phrase | removes the session record |
| `judgments list\|show\|verify` | The chained record of every judged call | agent | reads |
| `judgments archive [--older-than 30d] [--dry-run] [--json]` | Compress verdict files older than the cutoff; no record is deleted | agent | replaces `judgments.<time>.jsonl` with a checked `.gz` copy |
| `judgments acknowledge <id> [--reason TEXT]` | Record an examined chain break so `doctor` lists it as `judgments_acknowledged` (info) | operator, typed phrase | writes `judgments.acknowledged.json` |
| `replay --runtime TREE [--baseline TREE] [--days N] [--json]` | Replay the recorded judgment corpus through a candidate tree and the installed runtime and list every verdict that changes; exit 1 when a change is not named in the candidate's CHANGELOG section | agent | reads |
| `shadow status\|report [--json]` | Where a candidate runtime running in shadow disagrees with the live guard | agent | reads |
| `changes list\|show\|verify\|await` | Effect records of rulebook changes | agent | reads |
| `sessions list` | Recent sessions and the policy each started under | agent | reads |
| `editions [--check]` | What the standard and lock editions allow | agent | reads |
| `deployments [--scan]` | Where polispec is installed | agent | reads; `--scan` backfills the manifest |
| `exposure scan [REPO] [--remote R] [--ref REF] [--source SRC]` | Audit a branch before a push to a public remote and record an attestation. Since 0.57.2 it first refuses, with no record, a range in which any commit adds or changes `DECISIONS.md`, `TOKENS.jsonl`, or a path under `.rproject`, `.specstory` or `.tellem`, and fails when it cannot list the range; `--source` audits the local SRC that a `SRC:REF` push publishes to REF. The scan reads the remote tip with a bounded `git ls-remote` and fails when the remote cannot be reached. Each attestation carries `remote_tip` and an HMAC under `exposure.key` in the state home, and a record without a valid HMAC covers nothing; the audit command is resolved to an absolute path and its file digest is part of the record, so a changed `PATH` or binary invalidates earlier records | agent | runs `polispec.exposure.audit_command`; writes an attestation under the state home |
| `settings list\|get` | Effective settings and their source | agent | reads |
| `version` | Installed version | agent | reads |

## Validate and plan

| Verb | Use | Authority | Reads or writes |
| --- | --- | --- | --- |
| `validate KIND FILE` | Schema check with JSON pointers | agent | reads |
| `lint [PATH] [--host] [--shipped]` | Loader safety, drift, refs, descriptions | agent | reads |
| `plan TARGET` | Preview files, ledger effect, policy diff, probes, journal replay, classification, plan id | agent | reads; never applies exceptions |
| `apply TARGET` | Carry out a plan | agent for a tightening or neutral plan that is not global; otherwise agent + yes with `--confirm PLAN_ID` | writes files, commits with `--commit` |
| `behavior compile\|decide\|render\|drift\|lint\|export-package` | Application behavioral policy | agent | `render --write` writes surfaces |
| `contract check\|render\|digest\|diff\|export` | Behavior contracts | agent | `render --write` writes surfaces |
| `contract approve` | Record an approval | agent + yes | writes |
| `code detect\|chain\|show\|list\|check\|validate\|controls` | Code-spec packs | agent | reads |
| `code baseline\|generate\|classify` | Record a baseline, derive artifacts, propose classifications | agent | writes repository files |
| `roster resolve\|check` | Harness, model and effort of a role | agent | reads |
| `author draft\|adapters` | A validated draft and its plan | agent; not in the lock edition | starts a model session, writes nothing |
| `agents render PROJECT [--check]` | The `[ENVS]` row and `envs.md` | agent | writes generated files |

Plan targets: a package (`environment-control` and others), `project:ID`, `global`, `ledger --from FILE`. A plan is tightening, loosening, mixed or neutral. Loosening, mixed and global plans, status flips and enforce-mode changes need the user's yes before `apply --confirm PLAN_ID`.

## Install and operate

| Verb | Use | Authority | Reads or writes |
| --- | --- | --- | --- |
| `pin [--ref TAG] [--source SRC] [--accept-moved-tag] [--dry-run]` | Install a read-only release and swap `current`, after replaying the judgment corpus through it; refuses with `pin_unexplained_verdicts`, with `pin_tag_moved` when a tag already pinned now names another commit, and with `pin_tag_unverified` when `polispec.pin.allowed_signers` is set and the tag does not verify | agent + yes; `--accept-moved-tag` needs the operator's terminal and the typed phrase `accept moved tag <tag>` | writes the data home and `pinned-tags.json` in the state home |
| `shadow start --runtime TREE`, `shadow stop` | Run a candidate runtime in shadow beside the live guard, then end it | agent + yes | writes `shadow.json` in the state home |
| `install --harness H` | Wire hooks and skill links | agent + yes | writes harness settings, with backups |
| `uninstall --harness H` | Remove marked hooks and links | agent + yes | writes |
| `backup create\|list\|show\|verify\|status` | Copies of the harness configuration, taken before every change ([harness backups](harness-backup.md)) | agent | `create` writes a backup; the others read |
| `backup git` | Offer to install git for the backups | operator | may install git |
| `backup restore ID [--path P] [--dry-run]` | Put a backup back | agent for `--dry-run`; operator for the real one | writes, needs `restore harness config` |
| `uninstall --all`, `restore` | Remove or restore every deployment | operator | writes, needs `uninstall polispec` or `restore polispec` |
| `steward [--check]` | Stewardship rule links, runtime protection, pinned runtime | agent; `steward` itself agent + yes | `--check` reads |
| `settings set\|unset` | Change a setting | agent + yes | writes the settings file; refused while sealed |
| `ledger init` | Starter ledger, never overwrites | agent | writes a new file |
| `register PATH`, `unregister ID` | Govern a path outside a repository | agent for the plan; agent + yes with `--confirm` | writes the ledger through the plan path |
| `manifest ID [--write]` | Project manifest and badge | agent | `--write` commits on main |
| `manifest index --publish\|--unpublish` | Share the host index | operator | writes |
| `specs link\|status\|promote` | The `~/.polispec/specs` link | agent; repointing an existing link needs the operator's typed phrase | writes a link |
| `smoke record\|list\|show\|verify\|coverage\|run` | The smoke ledger and bundled suite | agent | `record` and `run` write the ledger unless `--no-record` |
| `judge status\|stop\|stats\|unit` | The resident judge; `stats` reports its latency and the launcher's fallbacks and denials, `unit` prints a systemd user unit | agent | `stop` ends the process |
| `judge serve`, `hook`, `code-hook` | Launcher and harness entry points | internal | |
| `web`, `web url` | Local web app for the person | operator; never driven by an agent | opens a server |

## Release

| Verb | Use | Authority | Reads or writes |
| --- | --- | --- | --- |
| `promote PROJECT --to test` | Fast-forward `test`, tag, run the gate | agent | writes branches and tags |
| `promote PROJECT --to stable` | Flip prod. When the candidate's proof manifest weakens proof against the stable tag, a second phrase `accept proof changes for <project>` follows the stable phrase | operator | |
| `deploy PROJECT test` | Deploy the test checkout | agent | |
| `deploy PROJECT stable` | Deploy or roll back prod | operator | |
| `pause --all`, `resume --all` | Switch every check off everywhere until resumed; the pause needs the phrase `pause polispec everywhere` | operator | |
| `pause PROJECT`, `allow-once ID [ID ...]` | Suspend the guard briefly, redeem one grant or several, each with its own typed phrase | operator | |
| `queue [--json] [--all]` | The authorizations waiting for the operator, with the reported tool, project, rules and command; `--all` adds those settled or lapsed in the last 24 hours. Under an active plane it needs the protected launcher and otherwise exits 3 with `operator_required`. | operator | reads |

An agent never pushes `test` or `stable` and never runs git against `stable`.

### Pinned tags

`pin` records each tag it pins as tag to commit in `pinned-tags.json` in the state home. A tag that already has a record and now resolves to another commit is refused with `pin_tag_moved`, which names both commits, because a tag that moves silently would put different code under the same release name. The operator accepts a moved tag with `--accept-moved-tag` from a real terminal and the typed phrase `accept moved tag <tag>`; an agent shell cannot. A rewrite of this repository's public history moves every tag, so after it each `pin` of an already pinned tag needs `--accept-moved-tag` once. `rplugin install` does not go through this check, so a host installed that way is unaffected.

Each source URL has its own cache of the source repository under the data home, named by a digest of the URL, so `--source B` never reads the cache of `--source A`. Setting `polispec.pin.allowed_signers` to an SSH allowed-signers file makes `pin` run `git verify-tag` against it and refuse an unsigned or unverified tag; with the setting unset, `pin` prints that the tag was not signature-checked. `install.sh` does the same with `POLISPEC_ALLOWED_SIGNERS` and prints the commit it pins.

## Prove features

Since 0.49.0. A repository that holds `specs/features.yml` proves each feature on each target with signed records in `proofs/` (`docs/schema.md`, `docs/operator.md`). `--json` is accepted by every verb.

| Verb | Use | Authority | Reads or writes |
| --- | --- | --- | --- |
| `proof run [FEATURE...] [--target T] [--out FILE]` | Run each feature's smoke command on the matching target, sign the result and append it; `--out` writes the records to FILE instead | agent | appends to `proofs/`, or writes FILE; exit 1 when any run failed or was blocked |
| `proof import FILE...` | Verify records from a peer or CI job against `trusted_producers` and the current digests, then append them | agent | appends to `proofs/` |
| `proof status [--ref REF]` | Every feature and target cell as proven, stale, failing, missing, excepted or not_applicable, then the unmapped changed files | agent | reads |
| `proof verify [--ref REF]` | Manifest schema, every proofs file's schema, chain and signatures, expired or over-long exceptions and unparsable producer keys; exit 1 on any finding | agent | reads |
| `proof except FEATURE [--target T]... --reason TEXT --owner NAME --expires DATE` | Add an exception to `specs/features.yml`, at most 90 days out | agent | writes the manifest; the operator confirms it at `promote --to stable` as a weakening change |
| `proof keygen` | Create the host producer key under a random or `--name` id, never the machine name, and print the `trusted_producers` entry to add | operator, on a terminal, after the typed phrase `create proof key` | writes the key under the state home |

## Authority and exceptions

| Verb | Use | Authority |
| --- | --- | --- |
| `catalog list\|show` | Shipped catalog specs and which are active | agent |
| `catalog activate\|deactivate\|provision` | Switch a catalog subspec or supply a host declaration | operator; refused while sealed |
| `exfil status\|scan\|routes\|classifier test` | The data-loss guard: its state, what it finds in a text, how it reads a call, and whether the classifier answers | agent |
| `exfil clear SESSION` | Forget what a session read | operator, on a terminal, after a typed phrase |
| `exceptions list` | Entries and recorded proposals | agent |
| `exceptions add\|promote\|remove` | Persist a lift for an ask or a rule warn | operator; refused while sealed |
| `harness grammar\|parse\|plan\|verify\|scan` | Native harness controls, read side | agent |
| `harness install` | Add a provably tightening user or project control | agent, after `--dry-run`; loosening, removal and managed scope are operator |
| `harness uninstall` | Remove an overlay | operator; a non-root user may remove their own unsealed overlay after the typed phrase |
| `plane status\|verify` | The sealed authority plane | agent |
| `plane activate\|rollback`, `seal` | Activate or seal | sealed operator |
| `authorizations status` | Protected authorization service | agent |
| `authorizations serve\|unit\|recover` | Run or render the service | operator |
| `delegate list\|status\|unit` | Application delegation | agent |
| `delegate grant\|revoke\|serve` | Let an application run granted verbs | operator |

## Which document explains a verb

| Verb family | Document |
| --- | --- |
| install, uninstall, promote, deploy, pause, sealing, exceptions, delegation | `docs/operator.md` |
| harness, plane, authorizations | `docs/harness-controls.md` |
| plan, apply, packages, modules | `docs/packages.md`, `docs/schema.md` |
| environments, resolve | `docs/environments.md` |
| behavior, contract, code | `docs/behavior.md`, `docs/contract.md`, `docs/code-specs.md` |
| roster | `docs/roster.md` |
| smoke | `docs/smoke.md` |
| proof | `docs/operator.md`, `docs/schema.md` |
| web, author, register, manifest | `docs/web.md` |
| changes, sessions, editions | `docs/effect.md` |
| every key of every file | `docs/schema.md` |
| writing an agent that uses polispec | `docs/agent-guide.md` |
