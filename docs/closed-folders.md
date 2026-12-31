# Close a folder to agents

An agent cannot get into a closed folder. Text from a closed folder is withheld from tool results and refused in calls that would send it on. A host that closes no folder sees no change in any verdict.

On a new Mac, follow [Close a folder on a new Mac](closed-folder-on-a-mac.md).

## Set it up on a fresh host

1. Install polispec and its hooks for Claude Code or Codex. Refusing a call needs the PreToolUse hook. Withholding a result needs the PostToolUse hook. Codex asks you to approve a new hook (`/hooks`) before it runs.
2. Turn the guard on once: `polispec catalog activate no-entry`. This activates two subspecs. `marked` refuses access (`G-NO-ENTRY`). `contents` keeps the folder's text from leaving (`G-CLOSED-FOLDER-LEAK`). On a sealed host, add both entries to `catalog/active.yml` in the seal source and seal again. A host that activated `no-entry` before 0.70.0 activates it once more to get `contents`.
3. Close a folder, in either of two ways:
   - Run `polispec no-entry close ~/private` at your own terminal. It puts an empty file named `.no-agents` in the folder, records it at once, and builds its text index. The folder and everything below it is closed. It refuses a folder that does not exist, a link, the root, and a folder that holds your home folder.
   - Put the `.no-agents` file in it yourself. polispec does not know the folder until a call names it or searches above it, and until then the wall does not hide it: a shell command that builds the path while it runs reaches it. Record it with `polispec no-entry close`.
   - List it in `global.yml`, then apply the change with `polispec plan global` and `polispec apply global --confirm <plan-id>`:

     ```yaml
     no_entry:
       paths:
         - ~/private
         - /srv/records
     ```

4. For a listed folder, build the text index at once with `polispec no-entry index`. `polispec no-entry status` lists the folders that are recorded.
5. Check with `polispec no-entry status` and `polispec doctor`. `polispec explain Bash 'cd ~/private'` shows a verdict without running anything.

The marker is quick and travels with the folder. The list is stronger: a search for markers below a large tree stops after 4,000 folders or 150 ms and then lets the call through, with the finding `no_entry_scan_truncated`. A listed path is always compared.

### One folder without the catalog spec

A live path entry in the ledger whose module has the key `no_entry` closes the folder of that entry, whether or not `no-entry` is activated. Copy `examples/modules/protected-folder.yml` into the global shelf as `paths/protected-folder.yml`, and add the entry:

```yaml
paths:
  - id: client-records
    kind: directory
    path: /srv/client-records
    status: live
    policy: paths/protected-folder.yml
```

Plan and apply both with `polispec plan` and `polispec apply`, then run `polispec no-entry index client-records`.

## What is refused

A call is refused when it:

- names the folder or a path in it, as a working folder, an argument, a redirect, an assignment, or a value of a tool's input,
- runs from a session inside the folder,
- names it on a Mac through `/System/Volumes/Data`, or by file number below `/.vol/`,
- reaches it through a symlink, a hard link, a glob, a brace expansion, a variable, or a text substitution made of `echo`, `printf`, `tr`, `rev`, `base64 -d`, or `xxd -r`,
- mentions it in the command text, also quoted, joined, percent encoded, base64 encoded, or hex encoded,
- runs a script, a Makefile, or a local program that mentions it,
- walks a folder above it without leaving it out: `find`, `grep -r`, `rg`, `tree`, `tar`, `cp -r`, `rsync`, `mv`, `rm -r`, `git add`, `git grep`, git commands that read the content of a repository which tracks files of the folder (`git show`, `log -p`, `diff`, `cat-file`, `archive`, `clone`, `worktree add`, `bundle`, `format-patch`, and `REV:path`), the Grep and Glob tools, search and delete tools of MCP servers, directory walks written in Python, Ruby, or Node, code indexers,
- follows links from such a walk into the folder, for example `find -L` or `grep -R`,
- lists a folder above it and feeds the names on, for example `ls $(ls)` or `ls | xargs cat`, or reads a list of paths with `xargs -a`,
- mounts the folder, or a folder above it, into a container,
- stops or starts the judge of the guard (`polispec judge stop` or `serve`), which only the owner does while a folder is closed.

To search around the folder, leave it out with the program's own option: `grep --exclude-dir=NAME`, `rg -g '!NAME'`, `fd -E NAME`, `tar --exclude=NAME`, or `find <dir> -path PATH -prune -o -print`.

A plain listing of the folder above stays allowed, also as `find -maxdepth 1` on its own or piped to `grep`, `head`, `tail`, or `sort`. The query and pattern fields of a search tool of an MCP server may name the folder. Writing the folder's name into a file's content, a commit message, a web search, or a helper agent's prompt is not a touch. A helper agent may be started with a prompt that names the folder, and each of its calls is judged like any other.

## What is withheld

polispec keeps keyed hashes of the folder's text, never the text itself: each run of five words, each token of eight or more characters with four or more digits, and each whole file. It reads text files, `docx`, `xlsx`, `pptx`, `odt`, and PDFs whose text is stored plainly. Limits are 20,000 files, 8 MB each, and 256 MB together.

- A result that holds the folder's text is withheld from the model, also when reversed, rot13, hex, base64, percent encoded, gzip, or zlib compressed. The session is recorded.
- A call is refused when it can send data out, or writes a file outside the folder, and holds the text; when it can send data out and names or runs a local file that holds it; or when the session already met the text. A helper agent whose prompt holds the text and names an outside address counts as a send. What counts as sending data out is the list that the send check uses: network programs, pushes, publishing and cloud tools, database clients, the clipboard, and code that reaches the network. A push is judged by the commits it would send.
- A picture in a result or in a sent file is compared by the digest of its bytes, and only its text chunks, comments, and bytes behind its end are scanned as text. This holds for the picture blocks of Claude's Read, of MCP results, and of Codex's `view_image` when the bytes are a PNG, JPEG, GIF, WebP, or BMP. A PDF is checked by digest, extracted text, and readable parts.
- A file that cannot be checked to its end refuses the call that sends it: more than 2 MB in one file, more than 4 MB or 1000 files in one call, or a scan longer than four seconds.
- While the index of a closed folder is missing, incomplete, damaged, or cannot be loaded, every send is refused and every result is withheld. The owner runs `polispec no-entry index [ID]` at their own terminal: a shell command of an agent runs behind the wall and cannot read the folder. A file that cannot be read keeps the index incomplete until it can be read or is removed. A session whose result was withheld counts as having met the folder's text; `polispec no-entry clear SESSION` removes the record, and the refusal names that command. A closed folder that does not exist and was never indexed refuses every send and withholds every result too: the reason names the folder and the entry, doctor reports it as an error, and no session is marked for it.
- A result that cannot be checked is withheld: the check crashes, runs out of time, cannot start, or the result is larger than 8 MB. When a module, the shelf, or the ledger cannot be read and the saved index is complete, the result is checked against it. When Ruby cannot start, this holds for Bash and Read results only; another result stays visible with a note not to use it.

The separate data-loss guard (`polispec.exfil`) runs in the same hook. The stricter verdict wins and both reasons are recorded.

## The wall: shell commands run with the folder hidden

Reading a command's text cannot catch every disguise of a path, so while a folder is closed every Claude Code shell command also runs with the folder hidden by the operating system: `sandbox-exec` on macOS, `bubblewrap` on Linux (`sudo apt install bubblewrap`). Where no wall can be built, shell commands are refused. `polispec no-entry selftest` proves the wall on your computer, and `polispec no-entry selftest --guard` proves that the hook refuses and withholds when it is allowed, broken, or left without Ruby.

No process that polispec starts for a command enters, lists, or opens a closed folder outside the wall, with two exceptions that you can tell apart:

- The index builder reads the folder to learn what its text looks like. It is its own process, `ruby --disable-gems <polispec>/lib/polispec/shield/index_worker.rb FOLDER_ID FOLDER_PATH SECONDS`. It lists and reads, and never changes into the folder.
- On Linux, `bwrap` takes a handle on the folder (`O_PATH`) while it mounts the wall over it. Nothing can be read through it.

What is different behind the wall:

- `open` and other ways to start an app do not work while a folder is closed (macOS).
- The command runs in a plain `shell -c`, without the aliases and functions of your interactive shell. In Claude Code, `cd` still carries over to the next command.
- A file in the folder that has a second name outside it (a hard link) is not hidden.
- A script written now and run later by you or a service runs outside the wall.
- On Linux the wall does not stop a running daemon or terminal server (a container engine, the systemd user manager, tmux) from reading the folder when a command asks it to. Only the text checks stand there.
- On Linux a command ended by a signal reports exit code 128 plus the signal number.
- Claude Code checks your allow rules against the rewritten command, so a command that such a rule let through can be held for your approval. With `Bash(ls:*)` allowed, `ls` is still asked about, and a run with no person to ask refuses it. polispec does not apply your allow rules itself: it cannot repeat exactly how Claude Code judges compound commands, redirections, and substitutions, and an `allow` answer from a hook would skip those checks. A rule that allows the launcher allows every command behind it, which is the same as allowing all of Bash. Your deny and ask rules for Bash still apply to the command as you wrote it.
- `Monitor`, typing into a running Codex shell, and shell commands of other harnesses are refused.

Codex works differently, as described below.

### polispec's own files

While a folder is closed, a Claude Code shell command can read but not change, move, or remove the files the protection stands on, also when it builds their paths while it runs:

- polispec's state folder, the ledger, the global shelf, `~/.config/polispec`, and `~/.config/rplugin`,
- the running polispec, `~/.local/bin/polispec`, `~/.rplugins/polispec`, and polispec's data folder,
- all of `~/.claude` and `~/.codex`, except where ordinary work writes: `~/.claude/projects`, `todos`, and `plans`, the `tmp` folder of a Claude Code background job, `~/.codex/memories`, and `~/.codex/log`,
- `~/.claude.json`, and the project's `.claude` settings, `hooks`, `skills`, `commands`, `agents`, and an existing `.mcp.json`,
- every file that a hook, the status line, a key helper, or an MCP server entry in those settings names, and what a link in those folders points to,
- `~/.config/systemd/user`, `~/.local/share/systemd/user`, `~/.config/autostart`, `~/.config/environment.d`, `~/.local/share/dbus-1/services`, and on a Mac `~/Library/LaunchAgents` and the login items record,
- your shell start files, your git settings, your Ruby gem folders, and each folder of `PATH` that comes before `ruby`, `git`, or `bash` and that you can write.

A command that runs another `codex` or `claude`, or installs a skill, a hook, or a plugin, fails, because those write into the held folders. On a Mac `crontab`, `at`, `batch`, `profiles`, and `sfltool` cannot be started; on Linux the wall gives no program more rights than the command has, so `crontab` and `at` cannot write.

It cannot read the judge's token or the index keys, and it cannot signal a program it did not start. Edits with an edit tool are judged by your rules as before. This also means that while a folder is closed an agent's shell command cannot run `polispec apply`, install a plugin, or write any of the above; you do that in your own terminal. `ps` and `kill` in a command see only that command's own programs on Linux, and a command cannot signal a server that an earlier command started.

While a folder is closed the hooks do not ask the warm judge, because nothing proves who answers on its port. Each judged call starts polispec, about 0.1 s more on the measured computer.

The wall adds to each shell command the time to start `sandbox-exec` or `bwrap` and to set up one rule per held place. On a Mac, a command that took 2 ms took 38 ms behind a wall with the closed folder alone. On a Linux computer with 140 held places, the launcher took 0.24 s, and 0.03 s with the closed folder alone; a configuration with few skills and plugins holds about 50 places. `polispec no-entry selftest` prints both figures for your computer. Building the list of held places adds about 0.02 s to the hook.

A settings file or folder that is a symbolic link, as dotfile setups often make, is held on a Mac together with what it points to. The Linux wall cannot hold a link, so while such a link stands among these places every shell command is refused, and the refusal and `polispec doctor` name it. Remove the link and move what it points to into its place. This includes the links that an rplugin install makes: `~/.local/bin/polispec`, `~/.rplugins`, and `~/.rplugins/polispec`. A link inside one of the folders above is held and needs no change.

On Linux, a settings file of Claude Code, Codex, or polispec that does not exist is created empty before the first command behind the wall, with the folder it belongs in, so that a command cannot create its own.

While a folder is closed, the hooks run `git` so that no program named by a repository starts: no hook, file system monitor, ssh command, transport, signature checker, or external diff. polispec also reads no working tree then, because a repository's filters would run: a file of a production checkout is not treated as released code, so reading it is judged as any production read, and the code review at the end of a turn does not see files that only a shell command changed.

On a Mac the wall also refuses the sockets of Docker, OrbStack, Colima, Rancher Desktop, Podman, and tmux, because those programs read files for whoever asks. `docker`, `podman`, and `tmux` therefore do not work in an agent's shell while a folder is closed.

Codex: a command is refused when the permission profile of the turn can write any of these files outside the project. The profile that `polispec install --harness codex` offers makes the project's `.claude` folder read-only. A command is not refused when a profile leaves it writable: if you use both agents in one project, keep that line, or a Codex command can change the settings that Claude Code reads there. `polispec doctor` reports a project setting that turns the hooks off.

Limits:

- Linux cannot keep a shell start file from being made where none is. polispec reads none, but your shell does, outside the wall; zsh reads `~/.zshenv` for every command. Create empty ones before you close a folder.
- A project's `.codex/config.toml` that does not exist can be created by a command.
- A command can write the small record that carries its working folder to the next command. That folder is entered only if it can be entered behind the wall.
- A program that already runs can be asked to read or write for the command. On Linux that is any daemon or terminal server, such as Docker, the systemd user manager, or tmux. On a Mac the sockets named above are refused; a daemon reached another way, for example over the network or through a socket elsewhere, is not.
- A repository's settings can still name programs that run when you, or an agent's harness, run `git` in it outside the wall.

### Programs that start later

A command can still leave a program that runs later, outside the wall, in these places:

- A script or program in the project that you, a build, a `git` hook or setting, or your editor runs.
- A file that a held script or settings entry reads or calls but does not name, and a script that a shell start file sources.
- A new `.mcp.json` in a project that has none. Claude Code asks before it uses one in an interactive session, but `claude -p`, Agent SDK sessions, cloud sessions outside a project's threads, and a bypass session with `skipDangerousModePermissionPrompt` set load it without asking, and its documentation does not say that a changed entry is asked about again.
- On a Mac, a script that a hook or settings entry names, when it lies in one of the folders that stay writable (`~/.claude/projects`, `todos`, `plans`, a background job's `tmp`, `~/.codex/memories`, `~/.codex/log`).
- The missing target of a link that points nowhere, inside a held folder.
- A project's `.codex` folder.
- On Linux, a shell start file that does not exist yet.
- Settings of your desktop, editor, `ssh`, or `fish`, and application launchers. On a Mac, preferences written with `defaults`.
- On Linux, anything that asks a running daemon to start it, such as the systemd user manager or Docker.

### Files attached to a prompt

Claude Code puts a file into the conversation when a prompt names it as `@path`, without a tool call. polispec reads the prompt first (`UserPromptSubmit` hook). A prompt that names a path into a closed folder is not sent. An attached file outside the folder that holds protected text is sent, and the session is recorded as having met that text. While the index of a folder is not usable, a prompt that attaches a file is not sent. `polispec doctor` reports a missing hook as `shield_prompt_missing`.

What this cannot see:

- A picture that you paste or drag into the prompt, a selection that your editor sends, and a resource of an MCP server.
- A command that you run yourself with `!`. Its output enters the conversation unchecked.
- A file imported with `@path` inside `CLAUDE.md`, which Claude Code loads when the session starts.
- Codex: a path named with `@` stays text, so Codex has to read the file in its sandbox, which denies the folder. A picture from the folder that you attach with the `@` picker, by pasting, or with `--image` reaches the model, and no hook sees it.

### Codex

With Codex on a Mac, an agent can enter the folder, but it cannot list or read it. With Codex on Linux, an agent cannot enter, list, or read the folder. This was measured with `codex sandbox` of Codex 0.173.0 on a Mac and 0.177.4 on Linux.

polispec does not wrap Codex commands: neither macOS nor Linux lets a second sandbox start inside Codex's own. Codex's sandbox hides the folder:

1. Run `polispec install --harness codex` at your own terminal. It shows the change to Codex's `config.toml` as a diff: one `"<folder>" = "deny"` line per closed folder in the filesystem table of the active permission profile, and, where no profile of your own is active, a profile named `polispec` that extends `:workspace` or `:read-only`. A `sandbox_mode` line replaces every profile, so the diff removes it. Type `deny` to accept. The old file is kept as `config.toml.before-polispec`.
2. Start a new Codex session, with Codex 0.173.0 or later.

While a folder is closed, a Codex shell command is refused unless the session record of Codex shows that the settings of this turn deny every closed folder and run inside Codex's sandbox. That covers full access and bypass mode, `--sandbox`, `-c` overrides, and another profile. A call that asks to run outside the sandbox or to widen it is refused when the record names the call. Running `polispec install --harness codex` again after a folder is opened removes its lines, as does `polispec no-entry open`.

Limits:

- On a Mac, `cd` into the folder stays possible from a program or a script; a `cd` that the text checks recognize is refused.
- A call in Codex's script mode that asks to leave the sandbox is not seen, because no record of the call exists before it runs. Codex 0.173.0 keeps a denied folder denied then; this was read in its source and has not been tried with a real Codex.
- A permission that you approve while a turn runs is not in the turn's settings.

## Opening a folder again

No pause, directory pause, exception, allow-once, or development mode lifts these two rules.

- A folder closed with `polispec no-entry close`: run `polispec no-entry open PATH` at a terminal. It removes the marker that `close` made, the record, and the index.
- A folder that you marked by hand: delete the marker yourself, then run `polispec no-entry open PATH`. A folder that was recorded stays closed until you do, so deleting the marker alone opens nothing.
- A listed folder or a path entry: remove it from `global.yml` or the ledger.
- A session that met protected text stays blocked from sending for seven days: `polispec no-entry clear <session>`.

An MCP server that never sends data off the machine can be declared with a rule above `G-CLOSED-FOLDER-LEAK`: `{ id: G-LOCAL, match: { class: [data.leak], server: <name> }, verdict: allow, reason: "local server" }`, on a path entry module.

## When something is broken

- If `global.yml` or a shelf module has a mistake but still parses, its listed folders stay closed and polispec records `no_entry_list_invalid`.
- If a file that mentions `no_entry` or `includes` no longer parses, or the memory of marked folders is damaged, every agent call is denied until you fix it.
- If a path entry's module stops loading, the folder stays closed from the saved record and `polispec doctor` reports it.

## What gets past

A hook judges a call before it runs and reads its result afterwards. It is not a wall. A separate user account that cannot read the folder, or an operating system sandbox, is the stronger wall. Use one when the content matters.

- A path that a program builds while it runs: a script file that computes it, a name read from another file, or a substitution made with a program not listed above.
- A walk started by a program polispec does not know as recursive, or a mount or a server that was started earlier.
- A marker below a tree too large to search within the bound, until the folder has been met once.
- `git status` and `git commit -a` run above a closed folder that git tracks.
- Reworded, summarized, translated, or retyped text. A number written with other separators than in the file, encryption, and any encoding not listed above.
- A copy inside a `.zip`, `.tar.gz`, or other archive sent as one file.
- A short secret without four digits, and a word or name shorter than five words.
- A picture of closed text, such as a screenshot or a scan. Nothing reads the text in a picture. A copy of a closed picture that was resized or saved again, and a closed picture printed as base64 text, are not recognized either.
- Text in a document whose text is not stored plainly or with plain compression.
- In a session that has not met the text, a program that opens an already leaked copy and sends it.
- A result is withheld only after the call ran. Its effects, and anything it sent, have already happened.
- Claude Code replaces a withheld result. Codex is given a block decision, which has not been proven to hide it. Other harnesses get the checks before a call only.
- Under `polispec.enforce: advise` nothing is refused or withheld.
- An agent that can edit the ledger, the global shelf, or polispec's state folder can remove the protection. Keep them sealed.
