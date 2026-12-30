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
#  Usage (on a fresh host the repo is not cloned yet, so run the copy you
#  scp'd or curl'd in -- NOT a path inside $REPO_DIR, which this script clones
#  into and which git refuses to clone into if it already has files):
#    sudo bash /root/vps-git-setup.sh
#
#  Interactive by design (it prompts for the git identity and waits while you
#  register the deploy key), so run it from a terminal -- not piped from curl.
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

# Every prompt below reads stdin. Reattach it to the terminal when the script
# itself arrived on stdin (curl | bash), and stop with an explanation when there
# is no terminal at all -- otherwise the first 'read' hits EOF and 'set -e'
# aborts the run with no output at all.
require_terminal() {
  [[ -t 0 ]] && return 0
  # '[[ -r /dev/tty ]]' is NOT a usable test here: the device node exists and is
  # world-readable even in a session with no controlling terminal, where opening
  # it fails with ENXIO. Probe by actually opening it, inside a subshell -- a
  # failed redirection on 'exec' is fatal to the shell that runs it, so the
  # subshell is what absorbs the failure instead of aborting the script with
  # bash's own terse "/dev/tty: No such device or address".
  if ( exec 3</dev/tty ) 2>/dev/null; then
    exec </dev/tty
    return 0
  fi
  echo "This script is interactive: it asks for your git identity and waits for" >&2
  echo "you to register the deploy key on GitHub. Run it from a terminal:" >&2
  echo "  sudo bash /root/vps-git-setup.sh" >&2
  exit 1
}

require_tools() {
  # Ubuntu's cloud image ships without git, and this is the first thing that runs
  # on a brand-new box -- so install it here instead of stopping to tell the
  # operator to run one apt command and start over.
  if ! command -v git &>/dev/null; then
    if [[ "${EUID:-0}" -eq 0 ]] && command -v apt-get &>/dev/null; then
      log "git is not installed; installing it"
      DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
      DEBIAN_FRONTEND=noninteractive apt-get install -y git || true
    fi
  fi
  if ! command -v git &>/dev/null; then
    echo "git is not installed and could not be installed automatically." >&2
    echo "Install it and re-run: sudo apt-get install -y git" >&2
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
  # ed25519 only, deliberately. GitHub's published fingerprint list covers RSA and
  # ECDSA too, but this script verifies exactly one of them -- so scanning all
  # three and appending the lot would trust two unverified host keys. An
  # interceptor could replay GitHub's real (public) ed25519 line to satisfy the
  # check below while getting its own RSA key written into known_hosts, then force
  # that algorithm on a later connection. One scanned key, one verified key.
  if ! ssh-keyscan -t ed25519 github.com >"$scanned" 2>/dev/null \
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

git is configured. Public deploy key (add to the repo as a READ-ONLY deploy
key: leave "Allow write access" unchecked, so a compromised server cannot
change the repo -> https://github.com/dhammaorg/calm-deploy/settings/keys):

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
  elif [[ -d "$REPO_DIR" && -n "$(ls -A "$REPO_DIR" 2>/dev/null)" ]]; then
    # git clone refuses a non-empty target, and under 'set -e' that would abort
    # here with git's terse message after all the work above. Say what to do.
    echo "error: $REPO_DIR exists, has files in it, and is not a git repo." >&2
    echo "git clone will not write into a non-empty directory. Move it aside:" >&2
    echo "  mv $REPO_DIR ${REPO_DIR}.bak && sudo bash /root/vps-git-setup.sh" >&2
    exit 1
  else
    log "Cloning $REPO_URL to $REPO_DIR"
    git clone "$REPO_URL" "$REPO_DIR"
  fi
}

require_terminal
require_tools
configure_git_identity
generate_ssh_key
configure_known_hosts
print_deploy_key
verify_github_auth
clone_repo

log "Done. Next: run vps-setup.sh to provision the host."
