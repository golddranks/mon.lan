#!/bin/sh
# Decrypt the sops-protected secrets into a directory for the build.
#
#   secrets-decrypt.sh <dir>
#
# params/secrets.json holds the `tokens` (@TOKEN@ values).
# params/files/ is the file tree: *.enc is decrypted with sops,
# everything else is copied as is.
#
# sops reads the age key from SOPS_AGE_KEY_FILE, which build.sh sets.
set -eu

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" >/dev/null 2>&1 && pwd -P)"
REPO_DIR="$(dirname "${SCRIPT_DIR}")"

dest="${1-}"
if [ -z "${dest}" ]; then
	echo "usage: $0 <dir>" >&2
	exit 1
fi
[ -f "${REPO_DIR}/params/secrets.json" ] || {
	echo "secrets-decrypt: ${REPO_DIR}/params/secrets.json not found" >&2
	exit 1
}

mkdir -p "${dest}"
sops --decrypt --input-type json "${REPO_DIR}/params/secrets.json" \
	>"${dest}/.secrets.json"
chmod 600 "${dest}/.secrets.json"

# Render the sed script build.sh feeds to `sed -f`.
# sed_escape backslash-escapes the | delimiter, the backslash and the ampersand,
# the three characters sed reads in replacement text.
jq -r 'def sed_escape: gsub("(?<c>[\\\\&|])"; "\\\(.c)");
	.tokens | to_entries[]
	| "s|@\(.key)@|\(.value | sed_escape)|"' \
	"${dest}/.secrets.json" >"${dest}/secrets.sed"
chmod 600 "${dest}/secrets.sed"

mkdir -p "${dest}/files"
if [ -d "${REPO_DIR}/params/files" ]; then
	(cd "${REPO_DIR}/params/files" && find . -type f) |
		while IFS= read -r rel; do
			rel=${rel#./}
			case "${rel}" in
			*.enc)
				rel=${rel%.enc}
				out="${dest}/files/${rel}"
				mkdir -p "$(dirname "${out}")"
				sops --decrypt --input-type binary \
					"${REPO_DIR}/params/files/${rel}.enc" >"${out}"
				chmod 600 "${out}"
				;;
			*)
				out="${dest}/files/${rel}"
				mkdir -p "$(dirname "${out}")"
				cp "${REPO_DIR}/params/files/${rel}" "${out}"
				chmod 644 "${out}"
				;;
			esac
		done
fi
