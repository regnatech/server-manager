# shellcheck shell=bash
#
# git.sh (deploy) — git operations used by update/rollback.

# deploy_git_sha <app_root> -> current HEAD sha (short). Empty if not a repo.
deploy_git_sha() {
  ssh_app_exec "$1" "git rev-parse --short HEAD 2>/dev/null || true"
}

# deploy_git_is_clean <app_root> — returns 0 if the working tree has no
# uncommitted changes.
deploy_git_is_clean() {
  local out
  out="$(ssh_app_exec "$1" "git status --porcelain 2>/dev/null")" || return 1
  [[ -z "$out" ]]
}

# deploy_git_valid <app_root> — returns 0 if it's a git repo with an origin.
deploy_git_valid() {
  ssh_app_exec "$1" "git rev-parse --is-inside-work-tree >/dev/null 2>&1 && git remote get-url origin >/dev/null 2>&1"
}

# _deploy_git_auth_url <remote> — echo a fetch URL with embedded credentials
# when we can supply them (GitHub HTTPS + a configured github_token), otherwise
# the remote unchanged. The token is used only for the transfer; it is never
# written to the persisted 'origin' URL or to .git/config.
_deploy_git_auth_url() {
  local remote="$1" tok
  if [[ "$remote" == https://github.com/* ]]; then
    tok="$(global_get github_token 2>/dev/null || true)"
    [[ -n "$tok" ]] && {
      printf 'https://x-access-token:%s@%s' "$tok" "${remote#https://}"
      return
    }
  fi
  printf '%s' "$remote"
}

# deploy_key_dir <site> — where `server git deploy-key` keeps a site's key.
deploy_key_dir() { printf '%s/keys/%s' "$REMOTE_ETC" "$1"; }

# deploy_key_ssh_command <site> — the core.sshCommand that pins a site's deploy
# key by absolute path, so it works whatever HOME the deploy runs with.
deploy_key_ssh_command() {
  local dir; dir="$(deploy_key_dir "$1")"
  printf 'ssh -i %s/deploy_ed25519 -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=%s/known_hosts' "$dir" "$dir"
}

# deploy_git_prepare_root <app_root> — make sure the checkout directory exists
# and belongs to the app user before the first clone. 'add' only registers the
# site, and git runs as the app user, which cannot create a directory under a
# root-owned parent (or write into an empty one root left behind). A directory
# that already holds files is never re-owned.
deploy_git_prepare_root() {
  local app_root="$1" owner="${_SSH_APP_USER:-}" d
  d="$(shq "$app_root")"
  if [[ -n "$owner" ]]; then
    local o; o="$(shq "$owner")"
    ssh_sudo "if [ ! -d $d ]; then install -d -m 755 -o $o -g $o $d; elif [ -z \"\$(ls -A $d)\" ]; then chown $o:$o $d; fi"
  else
    ssh_sudo "mkdir -p $d"
  fi
}

# deploy_git_clone <app_root> <remote> <branch> [site] — bootstrap a first deploy
# by fetching <remote> into a fresh repo at <app_root>, creating the directory
# first. Safe to run in a directory 'add' already created (e.g. holding a
# generated .env): existing untracked files are kept, and 'origin' is set to the
# clean, token-free URL. With [site], an SSH remote uses the site's deploy key
# from the very first fetch (when `server git deploy-key` has created one).
deploy_git_clone() {
  local app_root="$1" remote="$2" branch="$3" site="${4:-}" auth pin=":"
  auth="$(_deploy_git_auth_url "$remote")"
  if [[ -n "$site" && "$remote" != http* ]]; then
    local key; key="$(deploy_key_dir "$site")/deploy_ed25519"
    pin="if [ -r $(shq "$key") ]; then git config core.sshCommand $(shq "$(deploy_key_ssh_command "$site")"); fi"
  fi
  deploy_git_prepare_root "$app_root" || return 1
  ssh_app_exec "$app_root" "git init -q && { git remote get-url origin >/dev/null 2>&1 || git remote add origin $(shq "$remote"); } && { $pin; } && git fetch --depth 1 $(shq "$auth") $(shq "$branch") && git checkout -f -B $(shq "$branch") FETCH_HEAD"
}

# deploy_git_pull <app_root> <branch> [remote] — update the checkout to the
# remote branch tip. A managed checkout is a deploy target, not a dev tree, so
# we hard-reset to the fetched commit: this discards any local changes (e.g. a
# deploy-time `composer require`) so the next deploy never trips on a dirty tree.
# When [remote] is a GitHub HTTPS URL and a token is configured, fetch through an
# authenticated URL (keeping the token out of config); otherwise use origin.
deploy_git_pull() {
  local app_root="$1" branch="$2" remote="${3:-}" auth=""
  [[ -n "$remote" ]] && auth="$(_deploy_git_auth_url "$remote")"
  if [[ -n "$auth" && "$auth" != "$remote" ]]; then
    ssh_app_exec "$app_root" "git fetch $(shq "$auth") $(shq "$branch") && git checkout -f -B $(shq "$branch") FETCH_HEAD"
  else
    ssh_app_exec "$app_root" "git fetch --all --prune && git checkout -f -B $(shq "$branch") origin/$(shq "$branch")"
  fi
}

# deploy_git_reset <app_root> <target> — hard reset to a ref/sha (rollback).
deploy_git_reset() {
  local app_root="$1" target="$2"
  ssh_app_exec "$app_root" "git fetch --all --prune && git reset --hard $(shq "$target")"
}
