#!/usr/bin/env bash
# Publish 4shfoundation.org to Cloudflare, then check the live site. Run from anywhere: ./deploy.sh
# ./deploy.sh --check runs only the live checks (step 4), publishing nothing.
# Uses the wrangler login already on this laptop (the same one the video Worker deploys with).
# Everything printed is also saved in logs/deploy_<time>.log.
set -euo pipefail

WRANGLER="wrangler@4.176.0"   # exact pin: the newest release at least 7 days old when chosen (2026-12-25)
SITE="https://4shfoundation.org"

REPO="$(cd "$(dirname "$0")" && pwd)"
cd "$REPO"
mkdir -p logs
LOG="logs/deploy_$(date +%Y-%m-%d_%H%M%S).log"
exec > >(tee "$LOG") 2>&1

step() { echo; echo "== $* =="; }
die()  { echo; echo "STOPPED: $*"; echo "Log: $LOG"; exit 1; }

if [ "${1:-}" = "--check" ]; then
  echo "Checks only, nothing published."
else

step "1/4 Safety checks"
[ -z "$(git status --porcelain)" ] || die "uncommitted changes (commit first; only committed files are published)"
grep -q '"name": "foundation-site"' wrangler.jsonc || die "wrangler.jsonc is not the foundation-site Worker"
grep -q '"pattern": "4shfoundation.org"' wrangler.jsonc || die "wrangler.jsonc is not for 4shfoundation.org"
echo "Clean, publishing commit $(git log -1 --format='%h %s')"

step "2/4 Build ./build from committed files only"
rm -rf build
mkdir build
git archive --format=tar HEAD -- . \
  ':(exclude)CNAME' ':(exclude).gitignore' ':(exclude)wrangler.jsonc' ':(exclude)deploy.sh' \
  | tar -x -C build
for f in index.html 404.html privacy.html app/privacy.html app/terms.html _headers _redirects; do
  [ -f "build/$f" ] || die "build/$f is missing"
done
echo "$(find build -type f | wc -l) files, $(du -sh build | cut -f1)"

step "3/4 Publish ($WRANGLER)"
npx --yes "$WRANGLER" deploy || die "wrangler deploy failed (nothing changed if it failed before upload)"

fi

step "4/4 Live checks"
FAILS=0
ok()  { echo "  ok    $*"; }
bad() { echo "  FAIL  $*"; FAILS=$((FAILS + 1)); }

# The first deploy also issues the certificate: wait up to 5 minutes for the home page.
for i in $(seq 1 30); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "$SITE/" || true)"
  [ "$code" = "200" ] && break
  echo "  waiting for $SITE/ (got ${code:-no answer}), try $i of 30"
  sleep 10
done

# page PATH STATUS TEXT: the status code, and the text on the page
page() {
  local body code
  body="$(curl -s -w '\n%{http_code}' "$SITE$1" || true)"
  code="${body##*$'\n'}"
  body="${body%$'\n'*}"
  if [ "$code" != "$2" ]; then bad "$1 answered $code, expected $2"; return; fi
  if ! grep -qF "$3" <<<"$body"; then bad "$1 lacks \"$3\""; return; fi
  ok "$1 $code, has \"$3\""
  # No outside scripts, no trackers: only relative <script src=...>
  if grep -qiE '<script[^>]+src="(https?:)?//' <<<"$body"; then bad "$1 loads an outside script"; fi
  if grep -qiE 'googletagmanager|gtag\(|cloudflareinsights|beacon\.min\.js' <<<"$body"; then bad "$1 has a tracker"; fi
}
page "/"                 200 "Great minds think in every language"
page "/privacy.html"     200 "no analytics and no tracking cookies"
page "/app/privacy.html" 200 "Privacy Policy — 4sh"
page "/app/terms.html"   200 "Terms of Service — 4sh"
page "/no-such-page-$(date +%s)" 404 "Page not found"

# Files that must never be public
for p in /deploy.sh /wrangler.jsonc /CNAME /.gitignore /_headers /_redirects /logs/; do
  code="$(curl -s -o /dev/null -w '%{http_code}' "$SITE$p" || true)"
  [ "$code" = "404" ] && ok "$p 404" || bad "$p answered $code, expected 404"
done

# Headers on the home page: the security ones present, no cookies
h="$(curl -sI "$SITE/" || true)"
for want in "x-content-type-options: nosniff" "x-frame-options: DENY" "referrer-policy: strict-origin-when-cross-origin" "frame-ancestors 'none'"; do
  grep -qiF "$want" <<<"$h" && ok "header $want" || bad "header missing: $want"
done
for p in / /privacy.html /app/privacy.html /app/terms.html; do
  ph="$(curl -sI "$SITE$p" || true)"
  if [ -z "$ph" ]; then bad "$p no answer"; elif grep -qi '^set-cookie' <<<"$ph"; then bad "$p sets a cookie"; else ok "$p no cookie"; fi
done

# Dashboard settings: Always Use HTTPS, and the www -> apex redirect rule
hh="$(curl -sI http://4shfoundation.org/ || true)"
loc="$(grep -i '^location:' <<<"$hh" | tr -d '\r' || true)"
grep -qiF "location: https://4shfoundation.org/" <<<"$loc" && ok "http -> https" || bad "http not redirected to https (${loc:-no redirect})"
w="$(curl -sI https://www.4shfoundation.org/privacy.html || true)"
if grep -qE '^HTTP/[0-9.]+ 301' <<<"$w" && grep -qiF "location: https://4shfoundation.org/privacy.html" <<<"$w"; then
  ok "www -> apex (301, path kept)"
else
  bad "www not redirected to https://4shfoundation.org/ with a 301"
fi

echo
if [ "$FAILS" -eq 0 ]; then
  echo "ALL CHECKS PASSED. Log: $LOG"
else
  echo "$FAILS CHECK(S) FAILED. The new version is live. Fix and run ./deploy.sh again, or undo with"
  echo "npx $WRANGLER rollback (at the first go-live there is nothing to roll back to: re-add the GitHub DNS records)."
  echo "Log: $LOG"
  exit 1
fi
