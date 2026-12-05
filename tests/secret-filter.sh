#!/usr/bin/env bash
# Tests the commit-time secret filter (.githooks/pre-commit) in a throwaway git repository, then runs
# it against this repository's index, which must be clean. Needs only bash and git (no Docker).
#
# Run from the repository root:
#   bash tests/secret-filter.sh

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$REPO_DIR/.githooks/pre-commit"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

git init -q "$WORK/repo"
cd "$WORK/repo"
git config user.name "Secret Filter Test"
git config user.email "test@example.com"
git config core.hooksPath "$REPO_DIR/.githooks"
printf 'clean\n' >README.md
git add README.md
git commit -q -m "initial" || fail "A clean commit was blocked"

# Fake secrets are assembled at run time so this file never contains one literally.
expect_blocked() {
  local description="$1" file="$2" content="$3"
  printf '%s\n' "$content" >"$file"
  git add "$file"
  if git commit -q -m "$description" 2>"$WORK/err"; then
    fail "Not blocked: $description"
  fi
  grep -q "pre-commit: $file" "$WORK/err" || { cat "$WORK/err"; fail "No report for $file ($description)"; }
  if grep -qF -- "$content" "$WORK/err"; then
    fail "The hook printed the secret itself ($description)"
  fi
  git rm -q --cached "$file"
  rm -f "$file"
  echo "OK blocked: $description"
}

expect_allowed() {
  local description="$1" file="$2" content="$3"
  printf '%s\n' "$content" >"$file"
  git add "$file"
  git commit -q -m "$description" 2>"$WORK/err" || { cat "$WORK/err"; fail "Blocked by mistake: $description"; }
  echo "OK allowed: $description"
}

begin="-----BEGIN"
expect_blocked "private key" notes.txt "$begin OPENSSH PRIVATE KEY-----"
expect_blocked "GitHub token" config.sh "export GH=ghp_$(printf 'a%.0s' {1..36})"
expect_blocked "AWS access key" infra.txt "AKIA$(printf 'Q%.0s' {1..16})"
expect_blocked "WireGuard private key" wg0.conf "PrivateKey = $(printf 'A%.0s' {1..43})="
expect_blocked "MQTT password" mosquitto.env "MQTT_PASSWORD=$(printf 'f%.0s' {1..32})"
expect_blocked "YAML token" settings.yaml "auth_token: \"$(printf 'x%.0s' {1..24})\""
expect_blocked "customer email" customer.yaml "contact: pepe@$(printf 'gmail').com"

printf 'x\n' >id_ed25519
git add id_ed25519
git commit -q -m "key file" 2>"$WORK/err" && fail "Not blocked: key file name"
grep -q 'file name looks like a secret' "$WORK/err" || fail "No report for key file name"
git rm -q --cached id_ed25519 && rm -f id_ed25519
echo "OK blocked: key file name"

# shellcheck disable=SC2016
expect_allowed "variable references and placeholders" install.sh \
  'MQTT_PASSWORD=$password
password: ${MQTT_PASSWORD}
network_key: GENERATE
user: contact@example.com'
expect_allowed "explicit allow marker" fixture.txt \
  "MQTT_PASSWORD=$(printf 'f%.0s' {1..32})  # secret-scan: allow"
expect_allowed ".env.example" .env.example "MQTT_PASSWORD="

cd "$REPO_DIR"
bash "$HOOK" || fail "This repository's index contains possible secrets (see above)"
echo "OK: repository index is clean"
