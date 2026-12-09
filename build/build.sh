#!/bin/sh
set -eu

# Build one device's OpenWrt image with all settings baked in.
# Run through nix-run.sh, which enters the pinned environment and the VM:
#   ./nix-run.sh <device>

# OpenWrt release. Each device pins the sha256 of its own ImageBuilder tarball.
OPENWRT_VERSION="25.12.6"

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" >/dev/null 2>&1 && pwd -P)"
REPO_DIR="$(dirname "${SCRIPT_DIR}")"

DEVICE="${1-}"
# Target, profile, ImageBuilder checksum and certificates per device. The
# checksum belongs to the release above, so bump them together.
case "${DEVICE}" in
mon)
	TARGET_PATH="mediatek/filogic"
	PROFILE="glinet_gl-mt6000"
	IB_SHA256="8ce0da1e2fb3d0454ebeb1e3df5705f2145e09ffe6f00d5077c18369719daf83"
	CERTS="mon.drasa.eu ban.drasa.eu"
	;;
ban)
	TARGET_PATH="ath79/generic"
	PROFILE="tplink_archer-c7-v2"
	IB_SHA256="6f40746139c833336e67b03d5bdb0501d3a80fb789bf7e5b7a9b9984b83a5e23"
	CERTS=""
	;;
*)
	echo "usage: $0 <device>" >&2
	echo "devices: mon ban" >&2
	exit 1
	;;
esac

# The ImageBuilder tarball is named after the target, not the profile.
IB_TARGET="$(printf '%s' "${TARGET_PATH}" | tr '/' '-')"
IB_NAME="openwrt-imagebuilder-${OPENWRT_VERSION}-${IB_TARGET}.Linux-x86_64"
IB_TAR="${IB_NAME}.tar.zst"
IB_URL="https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/${TARGET_PATH}/${IB_TAR}"

# The repo is mounted from the host over sshfs, which refuses to follow the
# symlinks in the ImageBuilder's host tools ("Operation not permitted"). Do the
# build on the guest's own disk, then copy just the artifacts back into the repo.
BUILD_DIR="/var/tmp/monlan-build/${DEVICE}"
OUT_DIR="${SCRIPT_DIR}/.work/${DEVICE}"

VARS="${REPO_DIR}/params/vars.sed"

# SSH authorized_keys live in a separate repo; fetch them at build time.
# The routers take RSA only (dropbear has no ECDSA), so they get a key of
# their own; users/kon@kage is reserved for the P-384 key the hosts accept.
PUBKEYS_URL="https://raw.githubusercontent.com/golddranks/pubkeys/b33f1e15e71f2cedb073e1d2bfe36fd07bac152c/users/kon@routers"
PUBKEYS_SHA256="7b6481e78f38ac3471619266c09ca94c6ed7cfd946bfa53972260175dc4c3223"

# --- build dependencies ----------------------------------------------------
sudo apt-get install -y build-essential file gawk git wget unzip python3 zstd acme.sh jq

# Debian packages no sops, so the binary comes from its release, pinned by hash
# the way the ImageBuilder tarball is.
SOPS_VERSION="3.13.3"
SOPS_SHA256="e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b"
SOPS_BIN=/usr/local/bin/sops
if [ ! -x "${SOPS_BIN}" ]; then
	tmp=$(mktemp -d)
	wget -q -O "${tmp}/sops" \
		"https://github.com/getsops/sops/releases/download/v${SOPS_VERSION}/sops-v${SOPS_VERSION}.linux.amd64"
	echo "${SOPS_SHA256}  ${tmp}/sops" | sha256sum -c -
	sudo install -m 755 "${tmp}/sops" "${SOPS_BIN}"
	rm -rf "${tmp}"
fi
echo "${SOPS_SHA256}  ${SOPS_BIN}" | sha256sum -c -

# --- secrets ---------------------------------------------------------------
# The repo carries them only encrypted. Decrypt into a private directory on the
# guest's own disk and drop it when the build ends.
SECRETS_DIR=$(mktemp -d /var/tmp/monlan-secrets.XXXXXX)
# The rendered overlay carries the same substituted secrets.
# Drop it with the decrypted tree on every exit path.
cleanup() {
	rm -rf "${SECRETS_DIR}"
	if [ -n "${FILES_DIR:-}" ]; then
		rm -rf "${FILES_DIR}"
	fi
}
trap cleanup EXIT
export SECRETS_DIR
SOPS_AGE_KEY_FILE="${REPO_DIR}/build/.age-key"
if [ ! -f "${SOPS_AGE_KEY_FILE}" ]; then
	echo "ERROR: ${SOPS_AGE_KEY_FILE} is missing; it holds the age key." >&2
	exit 1
fi
export SOPS_AGE_KEY_FILE
"${SCRIPT_DIR}/secrets-decrypt.sh" "${SECRETS_DIR}"
SECRETS="${SECRETS_DIR}/secrets.sed"

# --- validate secret values -------------------------------------------------
# The root password hash is opaque, so a typo in it is invisible in a diff and
# `crypt()` will simply never match - silently locking you out of the device.
# secrets.sed uses SHA-512 crypt ($6$), whose digest is always 86 characters,
# so refuse to ship anything that is not a complete SHA-512 hash.
ROOT_HASH=$(jq -r '.tokens.ROOT_PW_HASH' "${SECRETS_DIR}/.secrets.json")
# The '$' characters below are literal grep anchors/escapes, not expansions.
# shellcheck disable=SC2016
printf '%s\n' "${ROOT_HASH}" |
	grep -Eq '^\$6\$[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}$' || {
	echo "ERROR: ROOT_PW_HASH is missing or not a SHA-512 crypt hash:" >&2
	echo "       '${ROOT_HASH}'" >&2
	echo "       Expected \$6\$<salt>\$<86-character digest>." >&2
	exit 1
}

# WG_PSK must be a 32-byte base64 key.
psk=$(jq -r '.tokens.WG_PSK' "${SECRETS_DIR}/.secrets.json")
printf '%s\n' "${psk}" | grep -Eq '^[A-Za-z0-9+/]{43}=$' || {
	echo "ERROR: WG_PSK is missing or not a 32-byte base64 key." >&2
	exit 1
}

# --- clean tree ------------------------------------------------------------
# The image records the commit it came from, so a build refuses a checkout that
# carries changes outside a commit. --no-optional-locks keeps the guest from
# writing the index: this checkout belongs to the host, read over sshfs.
changed=$(git --no-optional-locks -C "${REPO_DIR}" status --porcelain)
if [ -n "${changed}" ]; then
	printf 'refusing to build: the tree carries changes outside a commit:\n%s\n' \
		"${changed}" >&2
	exit 1
fi
COMMIT=$(git --no-optional-locks -C "${REPO_DIR}" rev-parse HEAD)

# --- render overlay (substitute params/vars.sed and secrets.sed in every file) ---
mkdir -p "${BUILD_DIR}"
FILES_DIR="${BUILD_DIR}/files"
rm -rf "${FILES_DIR}"
cp -a "${REPO_DIR}/image/${DEVICE}" "${FILES_DIR}"
find "${FILES_DIR}" -type f -exec sed -i -f "${VARS}" -f "${SECRETS}" {} +

# --- pinned host keys -------------------------------------------------------
# mon pins ban's host key for the checks that reach ban over ssh as ghost. The
# public half is committed next to the private one, so the pin is rendered from
# it here and cannot go stale when the key is rotated.
if [ -f "${FILES_DIR}/root/.ssh/known_hosts" ]; then
	BAN_PUB="${SECRETS_DIR}/files/ban/dropbear_rsa_host_key.pub"
	[ -f "${BAN_PUB}" ] || {
		echo "ERROR: ${BAN_PUB} is missing; it holds ban's host key public half." >&2
		exit 1
	}
	sed -i "s|@BAN_HOST_KEY@|$(cat "${BAN_PUB}")|" "${FILES_DIR}/root/.ssh/known_hosts"
fi

# git records only the executable bit, so files carried in the overlay arrive
# as 0644. crond would still read the crontab, and mon-send would still read the
# mail config, but neither should be world-readable.
if [ -f "${FILES_DIR}/etc/crontabs/root" ]; then
	chmod 600 "${FILES_DIR}/etc/crontabs/root"
fi
if [ -f "${FILES_DIR}/etc/msmtprc" ]; then
	chmod 600 "${FILES_DIR}/etc/msmtprc"
fi

# These stay root-only because they carry secrets: WireGuard keys (network),
# WiFi PSKs (wireless), and the Gandi token (acme, ddns).
for cfg in network wireless acme ddns; do
	if [ -f "${FILES_DIR}/etc/config/${cfg}" ]; then
		chmod 600 "${FILES_DIR}/etc/config/${cfg}"
	fi
done

# --- commit ----------------------------------------------------------------
# Which commit the image came from, so the running box can say it.
printf '%s\n' "${COMMIT}" >"${FILES_DIR}/etc/mon-commit"

# --- validate the render ----------------------------------------------------
# Any '@TOKEN@' left in the rendered overlay means a value was never
# substituted. Baking a placeholder is silent and dangerous (a literal
# '@MAIN_WIFI_PW@' passphrase, an '@GANDI_API_KEY@' that always 401s), so refuse.
UNSUBSTITUTED=$(grep -rlE '@[A-Z_][A-Z_0-9]*@' "${FILES_DIR}" 2>/dev/null) || true
if [ -n "${UNSUBSTITUTED}" ]; then
	echo "ERROR: unsubstituted token(s) in the rendered overlay:" >&2
	printf '%s\n' "${UNSUBSTITUTED}" >&2
	echo "       Fill them in in params/secrets.json or params/vars.sed." >&2
	exit 1
fi

# --- ssh keys --------------------------------------------------------------
# Password auth is off (image/<device>/etc/config/dropbear), so the image needs
# a key.
mkdir -p "${FILES_DIR}/etc/dropbear"

# Stable host keys, so a reflash does not invalidate clients' known_hosts.
# Dropbear generates whatever key is missing on first boot; with these present
# it uses them. They are per device and kept out of git (see .gitignore).
if [ -d "${SECRETS_DIR}/files/${DEVICE}" ]; then
	for key in "${SECRETS_DIR}/files/${DEVICE}"/dropbear_*_host_key; do
		[ -f "${key}" ] || continue
		cp "${key}" "${FILES_DIR}/etc/dropbear/"
		chmod 600 "${FILES_DIR}/etc/dropbear/$(basename "${key}")"
	done

	# LuCI's self-signed certificate. uhttpd generates a stock one ("OpenWrt")
	# if these are missing, so baking them keeps the panel's identity sane and
	# stable across reflashes.
	if [ -f "${SECRETS_DIR}/files/${DEVICE}/uhttpd.crt" ]; then
		cp "${SECRETS_DIR}/files/${DEVICE}/uhttpd.crt" "${FILES_DIR}/etc/uhttpd.crt"
		chmod 644 "${FILES_DIR}/etc/uhttpd.crt"
	fi
	if [ -f "${SECRETS_DIR}/files/${DEVICE}/uhttpd.key" ]; then
		cp "${SECRETS_DIR}/files/${DEVICE}/uhttpd.key" "${FILES_DIR}/etc/uhttpd.key"
		chmod 600 "${FILES_DIR}/etc/uhttpd.key"
	fi
fi

wget -q -O "${FILES_DIR}/etc/dropbear/authorized_keys" "${PUBKEYS_URL}" || true
[ -s "${FILES_DIR}/etc/dropbear/authorized_keys" ] ||
	{ echo "ERROR: no SSH keys fetched from ${PUBKEYS_URL}" >&2; exit 1; }
# RSA only: dropbear in OpenWrt 25.12 is built without ECDSA, so the P-384
# key the hosts use cannot authenticate here. The keys are fetched over the
# network at build time, and a key of another type is a change to notice, not
# a variant to accommodate.
bad=$(awk '!/^[[:space:]]*(#|$)/ && !/(^|[[:space:]])ssh-rsa[[:space:]]/' \
	"${FILES_DIR}/etc/dropbear/authorized_keys")
[ -z "$bad" ] || {
	echo "ERROR: ${PUBKEYS_URL} has a key that is not RSA:" >&2
	echo "$bad" >&2
	exit 1
}
# The file comes over the network, so pin the exact bytes: a key that changes in
# the repo is a change to review here, not to pick up silently.
echo "${PUBKEYS_SHA256}  ${FILES_DIR}/etc/dropbear/authorized_keys" | sha256sum -c - ||
	{ echo "ERROR: ${PUBKEYS_URL} changed; review it and update PUBKEYS_SHA256" >&2; exit 1; }
# dropbear walks every component of the key path and refuses any that is
# writable by group/other. The build umask (002) would otherwise leave the
# directory at 0775 and the file at 0664, silently disabling key auth.
chmod 700 "${FILES_DIR}/etc/dropbear"
chmod 600 "${FILES_DIR}/etc/dropbear/authorized_keys"

# --- ghost key --------------------------------------------------------------
# mon's identity wherever it has to run something off the router: the NAT64
# datapath check and the certificate push on ban, and probes from the NixOS
# hosts, where it logs in as the unprivileged ghost user. The pair lives in the
# files tree (params/files/) and is split across the images: mon gets the
# private half, ban authorizes the public half.
GHOST_KEY="${SECRETS_DIR}/files/ghost/id_rsa"
if [ -f "${GHOST_KEY}" ]; then
	case "${DEVICE}" in
	mon)
		install -d -m 700 "${FILES_DIR}/root/.ssh"
		install -m 600 "${GHOST_KEY}" "${FILES_DIR}/root/.ssh/id_rsa"
		;;
	ban)
		[ -f "${GHOST_KEY}.pub" ] || {
			echo "${GHOST_KEY}.pub is missing; create it with:" >&2
			echo "  ssh-keygen -y -f ${GHOST_KEY} > ${GHOST_KEY}.pub" >&2
			exit 1
		}
		# ban runs mon's probes as the unprivileged ghost user (created at
		# first boot from /etc/ghost), so the key goes there and never into
		# the global authorized_keys, which is root's.
		mkdir -p "${FILES_DIR}/etc/ghost"
		awk '{ print "no-pty,no-port-forwarding,no-agent-forwarding,no-x11-forwarding", $1, $2, "ghost@mon" }' \
			"${GHOST_KEY}.pub" > "${FILES_DIR}/etc/ghost/authorized_keys"
		chmod 700 "${FILES_DIR}/etc/ghost"
		chmod 600 "${FILES_DIR}/etc/ghost/authorized_keys"
		;;
	esac
fi

# --- certificate cache: renew ----------------------------------------------
# The image carries a current certificate so that a flash does not spend one of
# Let's Encrypt's five issuances per 168 hours for the same name. prepare-cert
# issues through DNS-01 when the seed is inside 30 days of expiry and does
# nothing otherwise; the router keeps renewing its own certificate afterwards.
"${SCRIPT_DIR}/prepare-cert.sh" ${CERTS}

# --- certificate cache: bake ------------------------------------------------
# `sysupgrade -n` wipes /etc, so the image carries the certificate
# build/prepare-cert.sh left in build/.acme, a cache that saves a reissue across
# flashes. For mon the certificate alone is not enough: acme-common decides
# between renew and issue by whether /etc/acme/<name>_ecc exists, never by the
# certificate the service loads, so an image with the certificate but no store
# still issues on first boot. Both halves are baked.
# A missing cache is a warning, not an error.
ACME_HOME="${SCRIPT_DIR}/.acme"
case "${DEVICE}" in
mon)
	NGINX_SSL="${FILES_DIR}/etc/ssl/nginx"
	MON_CERT="${ACME_HOME}/mon.drasa.eu_ecc"
	if [ -s "${MON_CERT}/fullchain.cer" ] && [ -s "${MON_CERT}/mon.drasa.eu.key" ]; then
		mkdir -p "${NGINX_SSL}"
		cp "${MON_CERT}/fullchain.cer" "${NGINX_SSL}/mon.drasa.eu.crt"
		cp "${MON_CERT}/mon.drasa.eu.key" "${NGINX_SSL}/mon.drasa.eu.key"
		chmod 600 "${NGINX_SSL}/mon.drasa.eu.key"
	else
		echo "WARNING: baking no certificate; mon serves the self-signed placeholder until it issues its own." >&2
	fi

	# acme.sh's own store, which is what decides renew vs issue. Only names with
	# an issued certificate are taken, so a failed issuance cannot make the image
	# look as if it already had one.
	for name in ${CERTS}; do
		[ -s "${ACME_HOME}/${name}_ecc/${name}.cer" ] || continue
		mkdir -p "${FILES_DIR}/etc/acme"
		cp -a "${ACME_HOME}/${name}_ecc" "${FILES_DIR}/etc/acme/"
		# acme.sh records the builder's paths in its config file as the cert
		# install location. Those paths don't exist on the router, so delete
		# those lines from the config file, and let OpenWrt's wrapper do the
		# install.
		sed -i '/^Le_Real[A-Za-z]*Path=/d' \
			"${FILES_DIR}/etc/acme/${name}_ecc/${name}.conf"
	done
	# Only the per-name directories and the account under ca/: account.conf
	# holds the build host's PATH and saved environment, which acme-common
	# supplies itself on the router.
	if [ -d "${FILES_DIR}/etc/acme" ] && [ -d "${ACME_HOME}/ca" ]; then
		cp -a "${ACME_HOME}/ca" "${FILES_DIR}/etc/acme/"
		find "${FILES_DIR}/etc/acme" -name account.key -exec chmod 600 {} +
	fi
	;;
ban)
	# When present this overrides the self-signed pair copied above from
	# params/files/ban; when absent the self-signed pair is the intended fallback.
	BAN_CERT="${ACME_HOME}/ban.drasa.eu_ecc"
	if [ -s "${BAN_CERT}/fullchain.cer" ] && [ -s "${BAN_CERT}/ban.drasa.eu.key" ]; then
		cp "${BAN_CERT}/fullchain.cer" "${FILES_DIR}/etc/uhttpd.crt"
		cp "${BAN_CERT}/ban.drasa.eu.key" "${FILES_DIR}/etc/uhttpd.key"
		chmod 600 "${FILES_DIR}/etc/uhttpd.key"
	fi
	;;
esac

# --- fetch image builder ---------------------------------------------------
cd "${BUILD_DIR}"
wget -nc -q "${IB_URL}"
echo "${IB_SHA256}  ${IB_TAR}" | sha256sum -c -
rm -rf "${IB_NAME}"
tar --zstd -xf "${IB_TAR}"

# --- package set (pre-flight) ------------------------------------------------
# The ImageBuilder tarball is pinned by checksum, but the package feeds are not:
# they are fetched at build time and updated in place (luci and uhttpd moved
# between two builds a day apart). The recorded manifest is the lock, so resolve
# the set before the image is built: a build that would ship different versions
# stops here, without an image on disk to be mistaken for a finished one.
PACKAGES_LIST=$(grep -v -e '^#' -e '^$' "${SCRIPT_DIR}/packages/${DEVICE}.txt" | tr '\n' ' ')
MANIFEST="${SCRIPT_DIR}/manifests/${DEVICE}.manifest"

cd "${BUILD_DIR}/${IB_NAME}"
make -s manifest PROFILE="${PROFILE}" PACKAGES="${PACKAGES_LIST}" \
	>"${BUILD_DIR}/resolved.manifest"

if [ -f "${MANIFEST}" ] && ! diff -u "${MANIFEST}" \
	"${BUILD_DIR}/resolved.manifest" >"${BUILD_DIR}/manifest.diff" 2>&1; then
	cat "${BUILD_DIR}/manifest.diff" >&2
	echo >&2
	echo "ERROR: the feeds resolve a different package set than ${MANIFEST}." >&2
	echo "Nothing has been built. To accept it, record the set and build again:" >&2
	echo "  cp '${BUILD_DIR}/resolved.manifest' '${MANIFEST}'" >&2
	exit 1
fi

# --- build -----------------------------------------------------------------
make image \
	PROFILE="${PROFILE}" \
	PACKAGES="${PACKAGES_LIST}" \
	FILES="${FILES_DIR}"

# --- collect artifacts -----------------------------------------------------
# Only the top-level target files (image, manifest, ...); the rendered overlay
# stays in the guest, since it carries the substituted secrets.
rm -rf "${OUT_DIR}"
mkdir -p "${OUT_DIR}/targets"
find "bin/targets/${TARGET_PATH}" -maxdepth 1 -type f \
	-exec cp -a {} "${OUT_DIR}/targets/" \;

# --- package set (race guard) ------------------------------------------------
# The pre-flight compared the feed set before building; a mirror that moves
# between then and now leaves the image carrying a set nobody reviewed.
built_manifest=$(find "${OUT_DIR}/targets" -maxdepth 1 -name '*.manifest' | head -n 1)
if [ -n "${built_manifest}" ] && [ -f "${MANIFEST}" ]; then
	if ! diff -u "${MANIFEST}" "${built_manifest}" >"${BUILD_DIR}/manifest.diff"; then
		echo "ERROR: resolved package versions differ from ${MANIFEST}:" >&2
		cat "${BUILD_DIR}/manifest.diff" >&2
		echo >&2
		echo "The image in ${OUT_DIR} is built from this set. If the change is" >&2
		echo "acceptable, record it and keep the image; no rebuild is needed:" >&2
		echo "  cp '${built_manifest}' '${MANIFEST}'" >&2
		exit 1
	fi
elif [ -n "${built_manifest}" ]; then
	echo "NOTE: no ${MANIFEST}; record the package set with:" >&2
	echo "  cp '${built_manifest}' '${MANIFEST}'" >&2
fi

echo
echo "==> ${DEVICE} artifacts in ${OUT_DIR}:"
find "${OUT_DIR}/targets" -maxdepth 1 -type f

echo
echo "Before flashing either mon or ban, mail the pre-flash state:"
echo "  ssh root@mon.lan /usr/libexec/mon-preflash"
