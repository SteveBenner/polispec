# Harness backups

polispec changes files that your coding agents depend on: hooks, settings, rules, and skill links of Claude Code, Codex, Hermes, and others. Since 0.72.0 it copies all of that configuration before it changes any of it. If the copy cannot be made, the change does not run.

Agents: read this page before you install, upgrade, or remove polispec, or apply a policy, on somebody's computer. The part for you is [For agents](#for-agents).

## The short version

- There is nothing to turn on, and no switch turns it off.
- One backup is taken before each command that installs, updates, or removes polispec, a policy, or a setting.
- With git, backups are commits in a repository that stays on your computer. polispec adds no remote, never pushes, and refuses to use the repository when it has one.
- Without git, polispec offers to install it. If you say no, each change gets its own zip file.
- Every backup is read back and compared before the change goes on.
- Uninstalling polispec leaves the backups where they are.

```
polispec backup list
polispec backup show hbk_0123456789ab
polispec backup restore hbk_0123456789ab --dry-run
polispec backup restore hbk_0123456789ab
```

## When a backup is taken

Before each of these commands does anything:

- `install`, `uninstall` (also `--all`), `restore`, `pin`, `steward`
- `apply`, `register`, `unregister`, `ledger init`
- `settings set`, `settings unset`
- `harness install`, `harness uninstall`, `seal`, `plane activate`, `plane rollback`
- `catalog activate`, `catalog deactivate`, `catalog provision`
- `exceptions add`, `exceptions promote`, `exceptions remove`
- `directives install`, `directives uninstall`, `no-entry close`, `no-entry open`
- `agents render`, `hook git install`, `hook git uninstall`, `specs link`, `specs promote`
- `promote`, `delegate grant`, `delegate revoke`, `proof except`
- `contract approve`, `contract render --write`, `behavior render --write`, `code generate`, `code baseline`
- `manifest --write`, `manifest --publish`, `manifest --unpublish`, `deployments --scan`
- `backup restore`

A change made through the web app is covered too. Dry runs, lists, checks, and help take no backup.

These take none, because they change no configuration: `pause`, `resume`, `allow-once`, `deploy`, and the guard itself while it judges calls.

`polispec backup create --reason "before I edit my hooks"` takes one whenever you like.

### Installing through rplugin

`rplugin install polispec` and `rplugin uninstall polispec` run `polispec backup create` before they change a harness. This needs an rplugin that knows the manifest key `before_change`. An older rplugin ignores the key and installs without a backup, and it does not say so. Update rplugin first.

rplugin runs the step without a keyboard, so polispec cannot offer to install git there. Without git it writes a zip. Run `polispec backup git` in your terminal to set git up.

### Installing through a plugin marketplace

Claude Code and Codex install marketplace plugins themselves. polispec does not run until they are done, so it cannot make a backup first. If polispec is already on the computer, run `polispec backup create` before you install or update the plugin. On a computer without polispec, use `install.sh`, which takes a backup before it changes a harness.

## What is in a backup

Everything below is included, for every harness found, not only for the one that is about to change.

| Harness or owner | Folder | Included |
|---|---|---|
| Claude Code | `~/.claude`, `CLAUDE_CONFIG_DIR`, `~/.claude.json` | settings, instructions, hooks, rules, agents, commands, skills, output styles, memory, plugin lists |
| Codex | `~/.codex`, `CODEX_HOME` | `config.toml`, `AGENTS.md`, hooks, rules, agents, prompts, skills, memories, automations |
| Hermes | `~/.hermes`, `HERMES_HOME` | configuration, hooks, skills, memories, schedules, profiles |
| Antigravity | `~/.gemini` | settings, skills, agents, rules, hooks, extension manifests |
| Pi | `~/.pi`, `PI_HOME` | settings, skills, extensions, prompts, agents, themes |
| DeepSeek TUI | `~/.dsh`, `~/.deepseek`, `DSH_HOME` | settings, skills, agents, hooks, rules, memory |
| Shared | `~/.agents` | skills, rules, plugin lists |
| Managed settings | `/etc/claude-code`, `/etc/codex`, `/etc/hermes`, `/etc/gemini-cli`, `/etc/polispec` | everything you can read |
| polispec | config folder, ledger, settings, global shelf, exceptions, catalog state, deployment records | everything that decides a verdict |
| Each project in the ledger | the project folder | `specs/polispec`, harness settings, hooks, rules, and instructions, and the git configuration and hooks |

File modes and links are recorded. A link is stored as a link, and a file it points to is stored with it. When a folder such as `~/.claude/skills` is itself a link, the files behind it are stored too. A link to a folder deeper inside is stored only as a link.

### What is left out

- **Login files.** `.credentials.json`, `auth.json`, `.env`, and files named like keys or tokens hold live logins. Each backup lists the ones it skipped by name. To store them too: `polispec settings set polispec.backup.logins on`. A settings file with a key written inside it is always stored, so treat the backup folder as private either way.
- **Chats, session logs, caches, and databases.** They can be many gigabytes, and polispec never writes to them.
- **Files over 32 MiB.** They are listed in the backup, and named on the screen.

## Where backups are kept

`~/.local/share/polispec/harness-backup/`, or the same folder under `POLISPEC_DATA_HOME` or `XDG_DATA_HOME`:

| Path | Holds |
|---|---|
| `repo/` | the git repository; each backup is one commit |
| `zips/` | the zip files, when git is not available |
| `index.jsonl` | one line for each backup |

Only your user can open the folder. polispec refuses to use it when it is a link, belongs to somebody else, or can be written by others.

The repository ignores your own git configuration, hooks, and signing, and no `.gitattributes` inside a copied folder can alter a file. polispec compares every stored file with the bytes that it read.

polispec deletes no backup. The one exception is a zip taken for a command that then failed, when it holds the same as the zip before it. `polispec doctor` shows the size and warns above 2 GiB, when a remote was added, and when the newest backup no longer verifies.

## Without git

When git is missing and you are at a terminal, polispec shows the exact command that would install it and asks. Only `y` or `yes` runs it. After a no, polispec does not ask again, and each change gets a zip file named after the time and the command. `polispec backup git` asks again.

`install.sh` needs git to fetch polispec, so it offers the same and stops, with nothing changed, when git stays missing.

## Putting a backup back

1. Find it: `polispec backup list`.
2. Preview it: `polispec backup restore <id> --dry-run`. It names every file that would change, and newer files that would stay.
3. Restore it: `polispec backup restore <id>`. Type `restore harness config` when asked. Add `--path <file or folder>` for a part of it.

A restore:

- checks the whole backup first, and uses nothing from a damaged one;
- takes a new backup of how things are now, so you can undo it;
- deletes nothing: a file that is newer than the backup stays;
- does not write through a link that the backup does not know;
- replaces each file in one step, so none is left half written.

It also puts back polispec's own files, such as the ledger and the list of closed folders. Look at the preview before you restore an old backup, because that can undo a protection you added later. Restart Claude Code or Codex afterwards.

`polispec restore` without `backup` is a different command. It brings polispec back after `polispec uninstall --all`.

### Without polispec

The backups are plain git and plain zip. `manifest.json` lists each file with its original path, mode, and digest, and the copies are under `files/` at their full path:

```
git -C ~/.local/share/polispec/harness-backup/repo log --oneline
git -C ~/.local/share/polispec/harness-backup/repo show HEAD:files/home/you/.claude/settings.json
```

## When a backup fails

The command stops with `backup_failed` and the reason, and nothing was changed. The usual reasons:

| Message | What to do |
|---|---|
| `cannot read <file>` | Fix the permissions of that file. |
| `the backup repository … has a remote` | Remove the remote with the command in the message. |
| `is a symbolic link`, `belongs to another user`, `is writable by its group or by others` | Fix the folder in the message. |
| `another polispec backup held …` | Another polispec command is running. Try again when it is done. |
| `more than 60000 configuration files`, `more than 1073741824 bytes of configuration` | Something large sits in a skills, hooks, or rules folder. Move it out. |

A full disk also stops the change.

## Limits

- The backups are on the same disk as the originals. They protect against a bad change, not against a lost disk.
- Another program can change a file while it is being copied. Each file is then stored as it was when it was read.
- Files of another user that you cannot read are listed, not stored.
- A program that runs as your user can reach the folder. The guard refuses an agent that tries to change it, which raises the cost and is not a security boundary.

## For agents

- Let the backup run. Do not look for a way around it, and do not point `POLISPEC_DATA_HOME` or `HOME` somewhere else to avoid it on a real computer.
- When a command stops with `backup_failed`, tell the person the reason. Do not repeat the change in another form.
- Before you change a harness's settings by hand, or install a marketplace plugin, run `polispec backup create --reason "<what you are about to do>"`.
- Tell the person the backup id that the command printed.
- `polispec backup list`, `show`, `verify`, `status`, and `restore --dry-run` are safe to run. The real restore is for the person, at their own terminal.
- Never edit, move, or delete anything in the backup folder, and never add a remote to the repository.
