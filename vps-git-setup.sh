#!/usr/bin/env bash
# =============================================================================
#  vps-git-setup.sh -- Configure git identity and a GitHub deploy SSH key
#
#  Prerequisite for cloning/pulling the private dhamma/CALM repo. Run this BEFORE
#  vps-setup.sh on a fresh host (it does not depend on the repo being present, so
#  you can scp just this file to a new box and run it).
#
#  It will:
#    1. Prompt for and set git user.email / user.name (global)
#    2. Generate an ed25519 SSH key if one is missing (no passphrase)
#    3. Add github.com to known_hosts (verified against GitHub's published
#       ed25519 fingerprint, not blind trust-on-first-use)
#    4. Print the public key to register as a GitHub deploy key
#    5. Wait for you to register the key, then verify auth (ssh -T)
#    6. Clone the repo to /opt/dhamma if it is not already there
#
#  Usage:
#    sudo bash /opt/dhamma/ops/vps-setup/vps-git-setup.sh
# =============================================================================

set -euo pipefail

log() { echo "==> $*"; }

# Resolve the home directory we are configuring (root when run via sudo).
HOME_DIR="${HOME:-/root}"
SSH_DIR="$HOME_DIR/.ssh"
KEY_FILE="$SSH_DIR/id_ed25519"
KNOWN_HOSTS="$SSH_DIR/known_hosts"
REPO_URL="git@github.com:dhammaorg/calm-deploy.git"
REPO_DIR="/opt/dhamma"

email=""
name=""

require_tools() {
  if ! command -v git &>/dev/null; then
    echo "git is not installed. Install it first (apt-get install -y git)." >&2
    exit 1
  fi
  if ! command -v ssh-keygen &>/dev/null; then
    echo "ssh-keygen not found (install openssh-client)." >&2
    exit 1
  fi
}

configure_git_identity() {
  local current_email current_name input_email input_name
  current_email="$(git config --global user.email || true)"
  current_name="$(git config --global user.name || true)"

  read -r -p "Git email${current_email:+ [$current_email]}: " input_email
  email="${input_email:-$current_email}"
  while [[ -z "$email" ]]; do
    read -r -p "Git email (required): " email
  done

  read -r -p "Git name${current_name:+ [$current_name]}: " input_name
  name="${input_name:-$current_name}"
  while [[ -z "$name" ]]; do
    read -r -p "Git name (required): " name
  done

  git config --global user.email "$email"
  git config --global user.name "$name"
  log "git identity set to: $name <$email>"
}

generate_ssh_key() {
  mkdir -p "$SSH_DIR"
  chmod 700 "$SSH_DIR"

  if [[ -f "$KEY_FILE" ]]; then
    log "SSH key already exists at $KEY_FILE (leaving it untouched)"
    if [[ ! -f "$KEY_FILE.pub" ]]; then
      log "Public key is missing; regenerating it from the private key"
      ssh-keygen -y -f "$KEY_FILE" >"$KEY_FILE.pub"
    fi
  else
    log "Generating ed25519 SSH key at $KEY_FILE"
    ssh-keygen -t ed25519 -C "$email" -f "$KEY_FILE" -N ""
  fi
}

configure_known_hosts() {
  touch "$KNOWN_HOSTS"
  chmod 600 "$KNOWN_HOSTS"
  if ssh-keygen -F github.com -f "$KNOWN_HOSTS" &>/dev/null; then
    return 0
  fi

  log "Adding github.com to known_hosts"
  local scanned
  scanned="$(mktemp)"
  if ! ssh-keyscan -t rsa,ecdsa,ed25519 github.com >"$scanned" 2>/dev/null \
    || [[ ! -s "$scanned" ]]; then
    rm -f "$scanned"
    echo "warning: could not reach github.com to fetch host keys; add them manually" >&2
    return 0
  fi

  # ssh-keyscan trusts whatever answers on port 22, so check the scanned
  # ed25519 key against GitHub's published fingerprint before trusting it.
  # https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints
  if ssh-keygen -lf "$scanned" 2>/dev/null \
    | grep -Fq "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU"; then
    cat "$scanned" >>"$KNOWN_HOSTS"
    log "github.com host key verified against the published ed25519 fingerprint"
  else
    echo "error: the host key served by github.com does not match its published" >&2
    echo "ed25519 fingerprint. Refusing to write known_hosts -- check the network" >&2
    echo "path (proxy, captive portal, interception) before continuing." >&2
    rm -f "$scanned"
    exit 1
  fi
  rm -f "$scanned"
}

print_deploy_key() {
  cat <<EOF

git is configured. Public deploy key (add to the repo as a deploy key with
write access -> https://github.com/dhammaorg/calm-deploy/settings/keys):

$(cat "${KEY_FILE}.pub")

EOF
  read -r -p "Press Enter once the key is registered on GitHub... "
}

verify_github_auth() {
  # GitHub exits 1 on a successful -T handshake, so check the greeting instead.
  # Run ssh with stdin off the terminal (</dev/null) and non-interactive
  # (BatchMode), pin the deploy key, and capture the output so we can show the
  # real error instead of silently swallowing it with `grep -q`.
  # StrictHostKeyChecking=yes, not accept-new: configure_known_hosts has already
  # written a fingerprint-verified entry, so there is nothing left to accept on
  # first use -- a missing entry here means the keyscan failed and should error.
  local out
  while true; do
    out="$(ssh -T \
             -o BatchMode=yes \
             -o StrictHostKeyChecking=yes \
             -o IdentitiesOnly=yes \
             -i "$KEY_FILE" \
             git@github.com </dev/null 2>&1 || true)"
    if grep -q "successfully authenticated" <<<"$out"; then
      log "GitHub authentication succeeded"
      return 0
    fi
    echo "GitHub authentication failed. ssh said:" >&2
    echo "$out" | sed 's/^/    /' >&2
    # Under StrictHostKeyChecking=yes a missing known_hosts entry fails here
    # too, and that has nothing to do with the deploy key -- name the real
    # cause instead of sending the user to the GitHub settings page.
    if grep -q "Host key verification failed" <<<"$out"; then
      echo "github.com is not in $KNOWN_HOSTS -- the earlier host-key fetch failed." >&2
      echo "Fix connectivity to github.com, then re-run this script." >&2
    else
      echo "Check that the deploy key is registered (with the right key)." >&2
    fi
    read -r -p "Press Enter to retry... "
  done
}

clone_repo() {
  if [[ -e "$REPO_DIR/.git" ]]; then
    log "$REPO_DIR is already a git repo (skipping clone)"
  else
    log "Cloning $REPO_URL to $REPO_DIR"
    git clone "$REPO_URL" "$REPO_DIR"
  fi
}

require_tools
configure_git_identity
generate_ssh_key
configure_known_hosts
print_deploy_key
verify_github_auth
clone_repo

log "Done. Next: run vps-setup.sh to provision the host."
