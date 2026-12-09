#!/bin/sh
# prepare-cert.sh <name>... - renew build/.acme's copy of the certificates the
# image carries, before the build bakes them.
#
# build.sh passes the names it bakes, so nothing here maps a device to names:
# mon's image stages ban's certificate too, since mon pushes it, so a mon build
# prepares both, and ban's prepares none.
#
# build/.acme is a cache, not a secret: it saves one of Let's Encrypt's five
# issuances per 168 hours across flashes, and if it is lost each router issues
# its own certificate on first boot. A store good for more than RENEW_DAYS is
# left alone, so an ordinary build talks to nothing.
#
# mon.drasa.eu and ban.drasa.eu are separate certificates on purpose: a shared
# one would put a key valid for mon.drasa.eu into ban's overlay.
#
# Validation is DNS-01: control is proved by a temporary TXT record written
# through the Gandi API, so no inbound path to the routers is involved.
#
# Every failure here is a warning: an image without a fresh certificate still
# boots, and the device issues or receives its own later.
set -eu

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" >/dev/null 2>&1 && pwd -P)"
REPO_DIR="$(dirname "${SCRIPT_DIR}")"

NAMES="$*"
[ -n "$NAMES" ] || exit 0
SECRETS_DIR="${SECRETS_DIR:-${REPO_DIR}}"
ACME_HOME="${SCRIPT_DIR}/.acme"
RENEW_DAYS=30

# acme.sh saves the Gandi token in account.conf.
# Keep it root-private even when the cached certificate is reused.
chmod 600 "${ACME_HOME}/account.conf" 2>/dev/null || true

# A cached certificate we can reuse: present, and valid beyond RENEW_DAYS.
seed_is_fresh() {
	[ -s "${ACME_HOME}/$1_ecc/fullchain.cer" ] &&
		[ -s "${ACME_HOME}/$1_ecc/$1.key" ] || return 1
	openssl x509 -in "${ACME_HOME}/$1_ecc/fullchain.cer" -noout \
		-checkend "$((RENEW_DAYS * 86400))" >/dev/null 2>&1
}

stale=
for n in $NAMES; do
	seed_is_fresh "$n" || stale="$stale $n"
done
if [ -z "$stale" ]; then
	echo "prepare-cert: cache is good for more than $RENEW_DAYS days, reusing it" >&2
	exit 0
fi

TOKEN=$(sed -n 's/^s|@GANDI_API_KEY@|\([^|]*\)|.*$/\1/p' "${SECRETS_DIR}/secrets.sed")
if [ -z "$TOKEN" ]; then
	echo "prepare-cert: no @GANDI_API_KEY@ in secrets.sed; building without fresh certificates" >&2
	exit 0
fi
GANDI_LIVEDNS_TOKEN="$TOKEN"
export GANDI_LIVEDNS_TOKEN

mkdir -p "$ACME_HOME" 2>/dev/null || true

for n in $stale; do
	# Returns 0 when issued, 2 when the cached certificate is still valid and
	# was left alone. Both mean the home holds a usable certificate afterwards.
	set +e
	acme.sh --home "$ACME_HOME" --server letsencrypt --keylength ec-384 \
		-d "$n" --dns dns_gandi_livedns --issue
	rc=$?
	set -e
	if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; then
		echo "prepare-cert: $n: issuance failed (acme.sh exit $rc); building without it" >&2
		continue
	fi

	if seed_is_fresh "$n"; then
		echo "prepare-cert: renewed $n" >&2
	else
		echo "prepare-cert: $n is still inside $RENEW_DAYS days" >&2
	fi
done
# acme.sh may have created or rewritten account.conf during the run.
chmod 600 "${ACME_HOME}/account.conf" 2>/dev/null || true
exit 0
