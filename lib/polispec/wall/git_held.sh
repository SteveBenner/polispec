#!/bin/bash
# SPDX-License-Identifier: MIT
git_held_pairs=(
  core.fsmonitor false
  core.untrackedCache false
  core.hooksPath /dev/null
  core.pager cat
  core.editor false
  core.askPass ""
  core.sshCommand false
  sequence.editor false
  credential.helper ""
  gpg.program false
  gpg.openpgp.program false
  gpg.ssh.program false
  gpg.x509.program false
  log.showSignature false
  commit.gpgSign false
  tag.gpgSign false
  tag.forceSignAnnotated false
  merge.verifySignatures false
  gc.auto 0
  maintenance.auto false
  protocol.allow never
)
git_held_index=0
while [ $((git_held_index * 2)) -lt "${#git_held_pairs[@]}" ]; do
  export "GIT_CONFIG_KEY_$git_held_index=${git_held_pairs[git_held_index * 2]}"
  export "GIT_CONFIG_VALUE_$git_held_index=${git_held_pairs[git_held_index * 2 + 1]}"
  git_held_index=$((git_held_index + 1))
done
export GIT_CONFIG_COUNT="$git_held_index" GIT_ALLOW_PROTOCOL="" GIT_NO_LAZY_FETCH=1 GIT_TERMINAL_PROMPT=0 GIT_OPTIONAL_LOCKS=0 GIT_PAGER=cat POLISPEC_GIT_HELD=1
unset GIT_EXTERNAL_DIFF GIT_CONFIG_PARAMETERS git_held_pairs git_held_index
