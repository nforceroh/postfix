#!/usr/bin/env bash
# Smoke tests for nforceroh/postfix. Pass an image reference as $1.
set -uo pipefail

IMAGE="${1:-ghcr.io/nforceroh/postfix:dev}"
export IMAGE
PASS=0
FAIL=0
SETTLE_SECONDS="${SETTLE_SECONDS:-15}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

check() {
	local label="$1"; shift
	if "$@" >/dev/null 2>&1; then
		echo -e "  ${GREEN}PASS${NC}  ${label}"
		PASS=$((PASS + 1))
	else
		echo -e "  ${RED}FAIL${NC}  ${label}"
		FAIL=$((FAIL + 1))
	fi
}

# Runs a command inside the image with the entrypoint bypassed. Use for static
# checks that must not depend on s6 init having run.
in_image() { docker run --rm --entrypoint sh "$IMAGE" -c "$1"; }

# Runs the image with the real entrypoint and greps its output.
check_output() {
	# Call as: check_output "label" "pattern" [docker opts...] -- <command...>
	local label="$1"; local pattern="$2"; shift 2
	local opts="" cmd="" seen_sep=0
	for arg in "$@"; do
		if [ "$arg" = "--" ]; then seen_sep=1; continue; fi
		if [ "$seen_sep" -eq 1 ]; then cmd="$cmd $arg"; else opts="$opts $arg"; fi
	done
	# shellcheck disable=SC2086
	if docker run --rm $opts "$IMAGE" $cmd 2>&1 | grep -qE -- "$pattern"; then
		echo -e "  ${GREEN}PASS${NC}  ${label}"
		PASS=$((PASS + 1))
	else
		echo -e "  ${RED}FAIL${NC}  ${label}"
		FAIL=$((FAIL + 1))
	fi
}

echo -e "${YELLOW}== nforceroh/postfix ==${NC}"
echo "  image: ${IMAGE}"

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
	echo -e "${RED}image ${IMAGE} not found — build it first (make build)${NC}"
	exit 1
fi

# --- entrypoint and s6 ------------------------------------------------------
check "s6 overlay entrypoint present" in_image 'test -x /init'
check "s6 service database is populated" \
	in_image sh -c '[ -d /etc/s6-overlay/s6-rc.d ] && [ -n "$(ls -A /etc/s6-overlay/s6-rc.d)" ]'

# --- static filesystem checks (need no external services) -------------------
check "external forwarding marker selects dedicated transport" \
	in_image "EXTERNAL_FORWARD_MARKER_TOKEN=smoke-token-0123456789abcdef0123456789abcdef MYHOSTNAME=mail.example.com MYNETWORKS=127.0.0.0/8 DOVECOT_HOST=127.0.0.1 DOVECOT_LMTP=24 DOVECOT_SASL=12345 SSL_CERT=/etc/ssl/cert.pem SSL_KEY=/etc/ssl/key.pem PROXY_MAILNAME=mail.example.com bash /etc/s6-overlay/s6-rc.d/init-postconf/run >/dev/null && grep -Fq 'FILTER external-forward:mail.twc.com' /etc/postfix/external-forward-routing.pcre && postmap -q 'X-Relayer-Forward: smoke-token-0123456789abcdef0123456789abcdef' pcre:/etc/postfix/external-forward-routing.pcre | grep -Fxq 'FILTER external-forward:mail.twc.com' && ! postmap -q 'X-Relayer-Forward: untrusted-marker' pcre:/etc/postfix/external-forward-routing.pcre | grep -q . && postmap -q 'X-Relayer-Forward: untrusted-marker' pcre:/etc/postfix/external-forward-marker-cleanup.pcre | grep -Fxq IGNORE"

# --- boot check -------------------------------------------------------------
# Leaf images need external services (databases, rspamd, ...) to settle, so
# still running after the settle window counts as success. A crash does not.
# The container is started detached because `timeout docker run` cannot reliably
# terminate a container whose main process ignores SIGTERM (podman in particular
# waits on its supervisor rather than the process).
echo
echo "  booting for ${SETTLE_SECONDS}s (still running afterwards is expected)"
BOOT_NAME="smoke-$$-$RANDOM"
docker run -d --name "$BOOT_NAME" "$IMAGE" >/dev/null 2>&1
sleep "$SETTLE_SECONDS"
BOOT_STATE=$(docker inspect --format '{{.State.Status}}:{{.State.ExitCode}}' "$BOOT_NAME" 2>/dev/null)
docker rm -f "$BOOT_NAME" >/dev/null 2>&1

case "$BOOT_STATE" in
	running:*) 
		echo -e "  ${GREEN}PASS${NC}  still running after ${SETTLE_SECONDS}s"
		PASS=$((PASS + 1))
		;;
	exited:0)
		echo -e "  ${GREEN}PASS${NC}  exited cleanly"
		PASS=$((PASS + 1))
		;;
	*)
		echo -e "  ${RED}FAIL${NC}  boot state ${BOOT_STATE:-unknown}"
		FAIL=$((FAIL + 1))
		;;
esac


echo
if [ "${FAIL}" -gt 0 ]; then
	echo -e "${RED}${FAIL} failed${NC}, ${PASS} passed"
	exit 1
fi
echo -e "${GREEN}all ${PASS} checks passed${NC}"
