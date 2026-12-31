# Protect a folder from agents

Two rules protect a folder. One refuses every call that enters, reads, lists, or changes it. The other keeps its text from leaving. A host without such rules sees no change in any verdict.

## Set it up

1. Copy `examples/modules/protected-folder.yml` into your global shelf, for example as `paths/protected-folder.yml`. Plan and apply it with `polispec plan global` and `polispec apply global --confirm <plan-id>`.
2. Add a live path entry to the ledger that points at the folder and names that module:

   ```yaml
   paths:
     - id: client-records
       kind: directory
       path: /srv/client-records
       status: live
       policy: paths/protected-folder.yml
   ```

   Plan and apply it with `polispec plan ledger --from <file>` and `polispec apply ledger --from <file> --confirm <plan-id>`.
3. Build the text index: `polispec shield index client-records`.
4. Check it: `polispec shield status client-records` lists the files, the fingerprints, the age, and every file left out. `polispec doctor` reports a missing or incomplete index, files left out, a harness whose PostToolUse hook does not reach polispec, and harness settings it cannot read.
5. Make sure the hooks are installed. The first layer needs PreToolUse. Withholding results needs PostToolUse. The plugin and `polispec install` register it for Claude Code and Codex. An install made before this version needs `polispec install` once more, and Codex asks you to approve the new hook (`/hooks`) before it runs.

`polispec explain Bash 'cd /srv/client-records'` shows the verdict without running anything.

## Layer 1: entering the folder (`path.touch`)

A call is refused when it:

- names the folder or a path in it, as a working folder, an argument, a redirect, an assignment, or any string value of a tool's input,
- reaches it through a symlink, a hard link, a glob, a brace expansion, or a variable,
- mentions it in the command text, also quoted, joined, percent encoded, base64 encoded, or hex encoded,
- runs a script, a Makefile, or a local program that mentions it,
- walks a folder above it (`find`, `grep -r`, `rg`, `tree`, `tar`, `cp -r`, `git add`, the Grep and Glob tools, code indexers) without leaving it out.

To search around the folder, leave it out with the program's own option: `grep --exclude-dir=NAME`, `rg -g '!NAME'`, `fd -E NAME`, `tar --exclude=NAME`, or `find <dir> -path PATH -prune -o -print`.

Writing the folder's name into a file's content, a commit message, a web search, or a helper agent's prompt is not a touch.

## Layer 2: text leaving (`data.leak`)

polispec keeps keyed hashes of the folder's text, never the text itself: each run of five words, each token of eight or more characters with four or more digits, and each whole file. It reads text files, `docx`, `xlsx`, `pptx`, `odt`, and PDFs whose text is stored plainly. Limits are 20,000 files, 8 MB each, and 256 MB together.

- After a call, a result that holds the folder's text is withheld from the model, also when reversed, rot13, hex, base64, percent encoded, gzip, or zlib compressed. The session is recorded.
- Before a call, it is refused when a call that can send data out, or writes a file outside the folder, holds the text, when a call that can send data out names or runs a local file that holds it, or when the session already met the text and the call can send data out.
- A call that sends out a file it names is refused when the file cannot be checked to its end: more than 2 MB in one file, more than 4 MB or 1000 files in one call, or a scan that takes longer than four seconds. A directory given to `tar`, `zip`, `7z`, `scp`, `rsync`, `rclone`, `aws`, or `gsutil` counts with everything below it. Files that only lie next to a script are read as far as the limits allow and do not cause a refusal.
- When the ledger, the global shelf, or a protecting module cannot be read, calls that name a known protected path are refused. A module that has never loaded protects nothing; session start and `polispec doctor` say so.
- A result that cannot be checked is withheld, and the session is recorded: the check crashes, takes longer than its limit, cannot start, the result is larger than 8 MB, or what it protects cannot be read. When a module, the shelf, or the ledger cannot be read and the folder's saved index is complete, the result is checked against that index. Claude Code gets the result in its own shape with every text replaced. When Ruby cannot start, this holds for Bash and Read results; a result of another tool then stays visible and gets a note not to use it. A result over 32 MB is treated the same way.
- When the check of a call crashes, the call is refused if a word or glob of it resolves into a protected folder, or if it can send data out and the session met protected text. Other calls pass.
- A recorded session stays blocked for seven days. Only the operator clears it: `polispec shield clear <session>`.
- An MCP server that never sends data off the machine can be declared by placing this rule before `G-FOLDER-LEAK`: `{ id: G-LOCAL, match: { class: [data.leak], server: <name> }, verdict: allow, reason: "local server" }`.

## What it cannot catch

A hook judges a call before it runs and reads its result afterwards. It is not a wall. An operating system sandbox, or a user account that cannot read the folder, is the stronger wall. Use one when the content matters.

- A path that is only put together while a program runs gets past layer 1, for example a script that walks `.` with `os.walk`, or `ls $(ls)`.
- Mounting or serving a folder above it through a tool polispec does not read as recursive, such as `docker run -v` or an MCP server's search, gets past layer 1.
- Reworded, summarized, translated, or retyped text gets past layer 2. So does a number written with other separators than in the file, encryption, and any encoding not listed above.
- A copy inside a `.zip`, `.tar.gz`, or other archive that is sent as one file is not unpacked (`gzip` of a single text is).
- A short secret without four digits, a word or name shorter than five words, and text in an image are not fingerprinted.
- In a session that has not met the text, a program that opens an already leaked copy and sends it (`python3 upload.py`) passes. So does `git push` of a repository that holds a copy.
- A result is withheld only after the call ran. Its effects, and anything it sent, have already happened.
- Withholding depends on the harness. Claude Code replaces the result. Codex is given a block decision, which has not been proven to hide the result. Other harnesses have layer 1 and the checks before a call only.
- Under `polispec.enforce: advise` nothing is refused or withheld.
- An agent that can edit the ledger or the global shelf can remove the protection. Keep them sealed.
