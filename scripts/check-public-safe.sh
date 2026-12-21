#!/usr/bin/env bash
# Blocks secrets and environment details from entering this public repository.
# Scans every tracked and staged file. Runs in CI and in the pre-commit hook.
#
# Add your own lab domains, hostnames or names to .public-safe-denylist
# (one per line, case-insensitive). That file is git-ignored: it never
# leaves your machine.
#
# Exit code: 0 = clean, 1 = findings.

set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2

SELF=scripts/check-public-safe.sh
FILES=$( { git ls-files; git diff --cached --name-only --diff-filter=ACMR; } | sort -u \
  | grep -v -x -e LICENSE -e "$SELF" )

FOUND=0
check() { # $1 = label, $2 = extended regex, $3 = allowlist regex (optional)
  local hits
  # shellcheck disable=SC2086
  hits=$(echo "$FILES" | xargs -r grep -n -I -E -i -H -- "$2" 2>/dev/null)
  # Remove only the allowed text, then keep the line if the pattern still
  # matches: an allowed value never hides a real one on the same line.
  [[ -n ${3:-} && -n $hits ]] && hits=$(echo "$hits" | ALLOW="$3" PAT="$2" perl -ne \
    'my ($t) = /^[^:]*:[0-9]+:(.*)$/s or next; $t =~ s/$ENV{ALLOW}/ /gi; print if $t =~ /$ENV{PAT}/i')
  if [[ -n $hits ]]; then
    echo "== $1"; echo "$hits"; FOUND=1
  fi
}

check "private key"        '-----BEGIN [A-Z ]*PRIVATE KEY-----'
check "OpenShift token"    'sha256~[A-Za-z0-9_-]{20,}'
check "JWT"                'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}'
check "pull secret"        '"auths"[[:space:]]*:'
check "kubeconfig secret"  '(client-key-data|client-certificate-data|token):[[:space:]]*[A-Za-z0-9+/=_.-]{20,}'
check "cloud/API key"      '(AKIA[0-9A-Z]{16}|ghp_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|xox[abp]-[A-Za-z0-9-]{10,})'
check "email address"      '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' \
                           '@example\.(com|org|net)'
check "IPv4 address"       '(^|[^0-9.])([0-9]{1,3}\.){3}[0-9]{1,3}([^0-9.]|$)' \
                           '(^|[^0-9.])(0\.0\.0\.0|127\.0\.0\.1|192\.0\.2\.[0-9]+|198\.51\.100\.[0-9]+|203\.0\.113\.[0-9]+)([^0-9.]|$)|Sections? [0-9]+(\.[0-9]+)+'
check "cluster hostname"   '(api|api-int|oauth-openshift|console-openshift-console)\.[a-z0-9-]+\.[a-z0-9.-]+|\.apps\.[a-z0-9-]+\.[a-z]{2,}' \
                           'example\.(com|org|net)'

if [[ -f .public-safe-denylist ]]; then
  while IFS= read -r term; do
    [[ -z $term || $term == \#* ]] && continue
    hits=$(echo "$FILES" | xargs -r grep -n -I -F -i -H -- "$term" 2>/dev/null)
    if [[ -n $hits ]]; then echo "== denylisted term (see .public-safe-denylist)"; echo "$hits"; FOUND=1; fi
  done < .public-safe-denylist
fi

if [[ $FOUND -eq 0 ]]; then echo "public-safe: clean"; else echo "public-safe: remove the findings above before committing"; fi
exit $FOUND
