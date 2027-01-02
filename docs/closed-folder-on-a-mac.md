# Close a folder on a new Mac

This page is for a Mac that has macOS, Claude Code, and Codex, and nothing else added. It takes polispec 0.70.0 or later. Type every command in Terminal yourself. An agent cannot do these steps for you: several of them ask you to type a phrase.

macOS brings Ruby, which polispec runs on. It brings `git` only after the Command Line Tools are installed: run `git --version`, and accept the installation if macOS offers it. Keep Claude Code and Codex up to date. Codex must be 0.173.0 or later.

## Install

1. Install polispec:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/SteveBenner/polispec/main/install.sh | sh
   ```

   When it asks about a second classifier, press Return.

2. Let Terminal find the `polispec` command:

   ```sh
   echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
   export PATH="$HOME/.local/bin:$PATH"
   ```

3. Turn enforcement on. Without this, polispec only records what it would have refused.

   ```sh
   polispec settings set polispec.enforce enforce
   ```

4. Turn the closed folder guard on. Type the phrase that it shows.

   ```sh
   polispec catalog activate no-entry
   ```

## Close one folder

The examples use `~/private`. Put your folder in its place.

1. Close it, and type the phrase that it shows:

   ```sh
   polispec no-entry close ~/private
   ```

   From this moment the folder is closed to agents. The command puts an empty file named `.no-agents` in the folder, records the folder, and learns what its text looks like, so that the text can be stopped from leaving. It must print `index complete`. It refuses a folder that does not exist, a link, your home folder, and the root.

2. After you add or change files in the folder, run `polispec no-entry index` again.

3. Tell Codex. `close` printed the lines that Codex's settings need. This writes them; type `deny` to accept. Press Return if it asks about a second classifier.

   ```sh
   polispec install --harness codex
   ```

4. Start Codex, type `/hooks`, and trust the polispec hooks. Then quit Codex, and start new Claude Code and Codex sessions.

5. Check:

   ```sh
   polispec no-entry status
   polispec doctor
   ```

Close every folder with this command. A `.no-agents` file that you put in a folder by hand also closes it, but only from the first time an agent's call names the folder; until then a shell command can reach it. `polispec no-entry status` lists the folders that are recorded.

## Prove that it works

Both commands make their own invented folder and leave yours alone. Each can take a few minutes and ends with a line of counts. The count of `failed` must be 0.

```sh
polispec no-entry selftest
polispec no-entry selftest --guard
```

`selftest` tries to get into a closed folder behind the wall, first without it and then with it. `selftest --guard` asks the real hooks to refuse and to withhold, also when they are broken on purpose. Its rows under `time to check a clean result` show how many seconds your Mac needs for a result of 100 KB and of 500 KB, next to the time after which the check stops and the result is withheld. In the first one, a row marked `LIMIT` shows something that is known to get through, `UNPROVEN` shows a name of the folder that does not work even without the wall, and `SKIP` shows a program that your Mac does not have.

## Open the folder again

```sh
polispec no-entry open ~/private
```

Type the phrase that it shows. This removes the `.no-agents` file that `close` made, the record, and the learned text. Deleting the file by hand opens nothing. The command then offers to take the folder out of Codex's settings; type `deny`. Start new Claude Code and Codex sessions.

A session that was shown the folder's text stays blocked from sending data out for seven days. `polispec no-entry status` lists such sessions, and `polispec no-entry clear <session>` releases one.

## Remove polispec

Open every closed folder first, as above, so that Codex's settings no longer deny it. Then:

```sh
polispec uninstall --all
```

It shows what it will remove and where it puts the backup, and asks you to type `uninstall polispec`. Afterwards, `~/.local/share/polispec` still holds the backup and the downloaded release, and `~/.codex/config.toml` can still hold an empty profile named `polispec`; the file as it was before is `~/.codex/config.toml.before-polispec`. Delete them when you no longer want them, and take the `PATH` line out of `~/.zshrc`.

## What agents can no longer do while a folder is closed

Claude Code:

- Enter, list, read, or change the closed folder, or search from a folder above it without leaving it out. Git commands that read the content of a repository which tracks files of the folder are refused too.
- Send data out that holds text of the folder.
- Start another app with `open`, send Apple events (`osascript` that drives an app), or create a launchd job.
- Start `crontab`, `at`, `batch`, `profiles`, or `sfltool`.
- Use `docker`, `podman`, or `tmux`, or reach OrbStack, Colima, or Rancher Desktop.
- Change polispec, its settings, `~/.claude`, `~/.codex`, the project's Claude Code settings, your shell start files, your git settings, or your Ruby gems. So an agent cannot install a skill, a hook, or a plugin, cannot run another `claude` or `codex`, and cannot run `polispec apply`. Do those in your own Terminal.
- Signal a program that it did not start.
- Use `Monitor`.

A command also runs without your shell's aliases and functions, and Claude Code can ask you to approve a command that one of your allow rules used to let through. In a run with no person to answer, such a command is refused.

Codex:

- List or read the folder. It can still enter it with `cd` from inside a script or program.
- Run a command with full access, in bypass mode, with `--sandbox`, or with another permission profile: each command is refused.
- Change the project's `.claude` folder.
- Type into a shell that is already running.

Shell commands of other agent programs are refused.

## When your Mac is busy

The checks have time limits, and a check that runs out of time does not let the call through. While a folder is closed, a harmless call can then be refused:

- `This output was withheld: it could not be checked for protected text.` The agent does not see the result of a call that did run. This happens first with large results, of some hundred kilobytes and more.
- `POLISPEC-EXFIL-UNAVAILABLE ... it ran out of its 3.0 s`. Claude Code asks you to approve a call that could send data, for example a search tool.
- `guard unavailable: it is busy and did not answer in time`. The call did not run, and nothing was decided about it. The agent sends it again by itself, up to three times.

Try again when the computer is less busy. If a message keeps coming on a computer that is not busy, run `polispec doctor`. These were seen with made load on a Linux computer; the times on your Mac differ.

A Mac with the stock `/bin/bash` starts no resident judge, so every call is judged cold: each one starts polispec again.

## All limits in one place

Read this before you trust the folder to it. A hook judges what an agent asks for, and the wall hides the folder from the commands it runs. A separate user account that cannot read the folder is a stronger protection.

Getting at the folder:

- A `.no-agents` file that you put in a folder by hand, without `polispec no-entry close`, closes it only after a call has named it once. A search from above a very large tree can miss such a file.
- A file in the folder that has a second name outside it (a hard link) is not hidden.
- A program that already runs can be asked to read for a command, for example over the network or through a socket that polispec does not know.
- With Codex, a `cd` into the folder stays possible from a program or a script.
- With Codex, a call in script mode that asks to leave the sandbox is not seen before it runs, and a permission that you approve while a turn runs is not checked. Codex 0.173.0 keeps a denied folder denied in script mode; this was read in its source and has not been tried with a real Codex.

The folder's text:

- Files that you give the agent yourself are not checked: a picture that you paste or drag into the prompt, a selection that your editor sends, the output of a command that you run with `!`, a file that `CLAUDE.md` imports with `@`, and in Codex a picture attached with the `@` picker, by pasting, or with `--image`.
- A resource of an MCP server is not checked.
- Reworded, summarized, translated, or retyped text is not recognized, nor numbers written with other separators, encrypted text, text inside a `.zip` or `.tar.gz` sent as one file, a secret shorter than eight characters or without four digits, or a phrase shorter than five words.
- Nothing reads the text in a picture, a screenshot, or a scan.
- A copy that already lies outside the folder is judged only when a call shows or sends it, and a program that opens such a copy and sends it by itself is not seen.
- A result is withheld only after the call ran. What it changed or sent has already happened.
- Claude Code replaces a withheld result. Codex is told to block it, which has not been proven to hide it.

Programs that start later, outside the wall. A command can leave one:

- in a script or program of the project that you, a build, a `git` hook or setting, or your editor runs,
- in a file that a held script or settings entry reads or calls without naming it, or a script that a shell start file sources,
- in a script that a hook or settings entry names, when it lies in one of the folders that stay writable (`~/.claude/projects`, `todos`, `plans`, a background job's `tmp`, `~/.codex/memories`, `~/.codex/log`),
- at the missing target of a link that points nowhere, inside a protected folder,
- in a new `.mcp.json` in a project that has none. Claude Code asks before it uses one in an interactive session, but `claude -p`, Agent SDK sessions, cloud sessions outside a project's threads, and a bypass session with `skipDangerousModePermissionPrompt` set load it without asking. Its documentation does not say that a changed entry is asked about again,
- in a new `.codex/config.toml` or another file of a project's `.codex` folder,
- in settings of your desktop, editor, `ssh`, or `fish`, in application launchers, or in preferences written with `defaults`.

Protection that you can switch off yourself:

- `polispec.enforce` set to `advise`, or polispec uninstalled.
- Running `polispec no-entry open`.
- A command that you type yourself, in Terminal or with `!`, is not behind the wall.

The full description is in [Close a folder to agents](closed-folders.md).
