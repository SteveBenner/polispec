#!/bin/sh
# SPDX-License-Identifier: MIT
set -eu

source_url="${POLISPEC_SOURCE:-https://github.com/SteveBenner/polispec.git}"
dry_run="${POLISPEC_DRY_RUN:-0}"

if [ -n "${POLISPEC_DATA_HOME:-}" ]; then
  data="$POLISPEC_DATA_HOME"
elif [ -n "${XDG_DATA_HOME:-}" ]; then
  data="$XDG_DATA_HOME/polispec"
else
  data="$HOME/.local/share/polispec"
fi

git_install_command() {
  as_root=""
  if [ "$(id -u)" != "0" ] && command -v sudo >/dev/null 2>&1; then
    as_root="sudo "
  fi
  if command -v apt-get >/dev/null 2>&1; then
    echo "${as_root}apt-get install -y git"
  elif command -v dnf >/dev/null 2>&1; then
    echo "${as_root}dnf install -y git"
  elif command -v yum >/dev/null 2>&1; then
    echo "${as_root}yum install -y git"
  elif command -v pacman >/dev/null 2>&1; then
    echo "${as_root}pacman -S --noconfirm --needed git"
  elif command -v zypper >/dev/null 2>&1; then
    echo "${as_root}zypper --non-interactive install git"
  elif command -v apk >/dev/null 2>&1; then
    echo "${as_root}apk add git"
  elif command -v brew >/dev/null 2>&1; then
    echo "brew install git"
  elif command -v port >/dev/null 2>&1; then
    echo "${as_root}port install git"
  elif command -v xcode-select >/dev/null 2>&1; then
    echo "xcode-select --install"
  fi
}

if ! git --version >/dev/null 2>&1; then
  git_command="$(git_install_command)"
  if [ "$dry_run" != "1" ] && [ -n "$git_command" ] && [ -z "${CLAUDECODE:-}" ] && (: </dev/tty) 2>/dev/null; then
    echo "polispec needs git to fetch the release and to keep backups of your harness configuration, and git is not installed." >/dev/tty
    echo "It can be installed with: $git_command" >/dev/tty
    printf 'Run that command now? [y/N] ' >/dev/tty
    answer=""
    read -r answer </dev/tty || answer=""
    case "$answer" in
      y | Y | yes | YES | Yes) $git_command </dev/tty >/dev/tty 2>&1 || true ;;
    esac
  fi
  if ! git --version >/dev/null 2>&1; then
    echo "polispec install: git is required and is not installed, so nothing was changed.${git_command:+ Install it with: $git_command}" >&2
    exit 1
  fi
fi

missing=""
command -v ruby >/dev/null 2>&1 || missing="$missing ruby"
if [ -n "$missing" ]; then
  echo "polispec install: missing:$missing" >&2
  exit 1
fi
if ! ruby -e 'exit(Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("2.6") ? 0 : 1)'; then
  echo "polispec install: ruby 2.6 or newer is required" >&2
  exit 1
fi

ref="${POLISPEC_REF:-}"
if [ -z "$ref" ]; then
  ref="$(git ls-remote --tags --refs -- "$source_url" \
    | sed -n 's|.*refs/tags/v\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$|\1|p' \
    | sort -t. -k1,1n -k2,2n -k3,3n \
    | tail -n 1)"
  if [ -z "$ref" ]; then
    echo "polispec install: no vX.Y.Z tag found at $source_url" >&2
    exit 1
  fi
  ref="v$ref"
fi

harness="${POLISPEC_HARNESS:-auto}"
if [ "$harness" = "auto" ]; then
  harness=""
  if command -v claude >/dev/null 2>&1 || [ -d "$HOME/.claude" ]; then
    harness="claude"
  fi
  if command -v codex >/dev/null 2>&1 || [ -d "$HOME/.codex" ]; then
    harness="${harness:+$harness,}codex"
  fi
elif [ "$harness" = "none" ]; then
  harness=""
fi

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$ref" -- "$source_url" "$tmp/src"

commit="$(git -C "$tmp/src" rev-parse HEAD)"
allowed_signers="${POLISPEC_ALLOWED_SIGNERS:-}"
if [ -n "$allowed_signers" ]; then
  if [ ! -f "$allowed_signers" ]; then
    echo "polispec install: POLISPEC_ALLOWED_SIGNERS names $allowed_signers, which is not a file" >&2
    exit 1
  fi
  tag_body="$(git -C "$tmp/src" cat-file tag "refs/tags/$ref" 2>/dev/null || true)"
  case "$tag_body" in
    *"-----BEGIN SSH SIGNATURE-----"*) ;;
    *)
      echo "polispec install: tag $ref does not carry an SSH signature, so it cannot be checked against $allowed_signers" >&2
      exit 1 ;;
  esac
  case "$tag_body" in
    *"-----BEGIN PGP"* | *"-----BEGIN SIGNED MESSAGE"*)
      echo "polispec install: tag $ref carries a signature that is not an SSH signature" >&2
      exit 1 ;;
  esac
  if ! git -C "$tmp/src" -c gpg.format=ssh -c gpg.program=/usr/bin/gpg -c gpg.ssh.program=/usr/bin/ssh-keygen -c gpg.x509.program=/usr/bin/gpgsm -c gpg.ssh.allowedSignersFile="$allowed_signers" verify-tag "$ref" >/dev/null 2>&1; then
    echo "polispec install: tag $ref is unsigned or does not verify against $allowed_signers" >&2
    exit 1
  fi
  echo "tag $ref verified against $allowed_signers"
else
  echo "tag $ref was not signature-checked; set POLISPEC_ALLOWED_SIGNERS to a signers file to require a verified tag"
fi
echo "pinning $ref at commit $commit"

if [ "$dry_run" = "1" ]; then
  ruby "$tmp/src/bin/polispec" pin --source "$source_url" --ref "$ref" --dry-run
  polispec_bin="$tmp/src/bin/polispec"
  extra="--dry-run"
else
  ruby "$tmp/src/bin/polispec" pin --source "$source_url" --ref "$ref"
  polispec_bin="$data/current/bin/polispec"
  extra=""
fi

wired=""
old_ifs="$IFS"
IFS=","
for h in $harness; do
  IFS="$old_ifs"
  set -- install --harness "$h"
  if [ -n "${POLISPEC_EXFIL_CLASSIFIER:-}" ]; then set -- "$@" --classifier "$POLISPEC_EXFIL_CLASSIFIER"; fi
  if [ "$dry_run" != "1" ] && (: </dev/tty) 2>/dev/null; then
    # shellcheck disable=SC2086
    "$polispec_bin" "$@" $extra </dev/tty
  else
    # shellcheck disable=SC2086
    "$polispec_bin" "$@" $extra
  fi
  wired="${wired:+$wired, }$h"
  IFS=","
done
IFS="$old_ifs"

echo
echo "pinned path: $data/current"
echo "hooks wired for: ${wired:-none}"
echo "ledger: run polispec doctor to see it; add a project with polispec apply environment-control --repo <repo>"
echo "polispec starts in advise mode: it logs verdicts and blocks nothing. Turn enforcement on with: polispec settings set polispec.enforce enforce"
case ":${PATH:-}:" in
  *":$HOME/.local/bin:"*) ;;
  *) echo "Add polispec to your PATH: export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
esac
echo "Next: polispec doctor"
