# POLISPEC — Obey the Policy of a Live Project

A live project is listed in the host's ledger (`POLISPEC_LEDGER`, else the `polispec.ledger` setting, else `~/.config/polispec/ledger.yml`) with `status: live` and carries a versioned policy under `specs/polispec/`. The guard reads that policy from the project's stable ref. Unsealed settings remain user-controlled; the sealed authority plane supplies the protected boundary and ignores mutable authority redirects. A project with `status: onboarding` is listed but not enforced.

## Three verdicts

Every tool call in a live project gets one verdict from the policy: `allow`, `warn`, or `deny`. Each carries a reason and a way forward. `deny` stops the call. `warn` is stern: it needs explicit confirmation from the user. Dev work on main stays frictionless.

## What agents never do

- Run git against the `stable` branch, or push, tag, or reset `test` or `stable` directly.
- Start, stop, restart, enable, or edit a live service unit.
- Edit files in a production checkout.
- Read or write production secrets. Release code in a prod checkout (tracked and unmodified) is readable; prod data, env files and declared secrets are not.
- Copy data between environments. Test holds de-identified data only.

## Warn handling

On a `warn` verdict, ask the user with the question tool. State what you are about to do and why, and proceed only on an explicit yes. Never self-redeem `polispec allow-once`, never retry the call in another shape, and never edit the ledger or `specs/polispec/**` to change a verdict (those edits are `warn` tier themselves).

## Fewer asks

Every ask blocks unattended runs, so aim at fewer distinct asks, not faster approvals. Name tools and commands plainly, run scripts by path rather than `eval`, `source` or `.`, and keep a command to one parseable line when planning. Never rework a call that was refused. When the same ask keeps recurring, tell the user which lever fits and who confirms it: declare the tool or MCP operation, narrow the rule, a persisted exception the operator records, allow-once last. A deny has no exception. The `polispec-advise` skill and `docs/agent-guide.md` hold the table.

Three refusals name their own way forward, and following it is not reworking. A deny that starts with "[POLISPEC internal] guard unavailable" is no verdict: the guard did not judge the call. Send the same call again, unchanged, as often and after the wait that the text gives, then stop and tell the user. Never change its shape, and never run `polispec doctor` for a guard that is only busy, because that loads the computer further. A deny that ends with "If the identical call is sent once more in this session, it is put to the user." refused a call the guard could not read, or a form its rule does not accept: send the plainer form the deny describes, and only when no plainer form does the job send the identical call once more so the user is asked. A deny that says the call is queued carries an authorization id for the operator: tell the user, go on with other work, and retry the exact call only after they say it is authorized.

## Promotion paths

Branches run main (dev) to test to stable (prod). Test fast-forwards only from main, and stable fast-forwards only from test; neither is ever rewritten. An agent promotes with `polispec promote <repo> --to test`, which allows on a green gate and denies on red, and tags the release. An agent never pushes `test` or `stable` directly. Only the operator (the person named by the `polispec.operator` setting) runs `polispec promote <repo> --to stable`, `polispec deploy <repo> stable`, `polispec pause`, and `polispec allow-once`, each with its required confirmation. Sealed actions also require authenticated privilege through the protected launcher; a TTY alone is insufficient. The operator may hotfix stable directly; the drift rule then forces the patch back into main before the next promotion.

## Roster

The project's `specs/polispec/roster.yml` governs the harness, model, and effort of every role, including interactive subagents and skill workflows. Session and subagent start inject the role's values. Spawn only within them.

## Environments

Projects use branches main, test, stable. Environment checkouts live at `~/.polispec/envs/<repo>/<env>`.

- Only the operator runs `polispec promote --to stable`, which flips the release to Latest. Rollback is `polispec deploy <repo> stable --tag vPREV`, also the operator only.

## Harness controls and protected authority

Agents may add only provably tightening controls at user or project scope. Sealing, managed changes, loosening, removal, and live activation belong to the authenticated operator. A broken existing seal fails closed rather than falling back to user settings.

Controls form an independent ceiling over environment policy. Pause and legacy grants cannot erase explicit control denials, protected-path refusals, root guard, or lock defaults. While the operator has activated the catalog spec `mcp/undeclared` on the host, standard undeclared MCP calls ask; without it they get no special verdict. The lock edition forces the spec on and denies them. The same holds for unknown non-read tools and the spec `tools/unknown`. Without native ask support, the action stays blocked until the operator grants the exact protected request. Only its bound action, complete ask set, policy and control digests, harness, user, and session may consume it once.

Keep positive diagnostic reads available on guard failure. Shell, MCP, web, delegation, mixed calls, and malformed mutation requests are not diagnostic-read exceptions. Report unsupported native evidence honestly; generated files do not certify lock.
