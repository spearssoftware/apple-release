#!/usr/bin/env bash
#
# Archive an iOS app, export it with the given ExportOptions.plist, and upload
# it to App Store Connect. Signing is automatic: -allowProvisioningUpdates plus
# the API key let xcodebuild use Apple's cloud-managed distribution certificate,
# so no certificate or profile is stored in secrets (the key needs the Admin
# role, or App Manager with access to cloud-managed certificates).
#
# On a fresh runner, automatic signing also creates an Apple Development
# certificate for the archive step on every run, until the account hits Apple's
# limit. DEVELOPMENT_SIGNING=false avoids that: the archive is built unsigned and
# only the export signs it. The app's entitlements normally travel in the
# archive's signature, so they are put there with an ad hoc signature instead,
# and checked again in the exported .ipa before anything is uploaded.
#
# If the export options set destination=upload, the export uploads; otherwise
# the exported .ipa is uploaded with altool.
#
# Inputs come from the environment (see archive-upload/action.yml). archive-path
# and ipa-path go to $GITHUB_OUTPUT before the upload, so a caller can still
# save the .ipa if the upload fails.

set -euo pipefail

: "${SCHEME:?set SCHEME}"
: "${EXPORT_OPTIONS:?set EXPORT_OPTIONS}"
: "${BUILD_NUMBER:?set BUILD_NUMBER}"
: "${OUTPUT_DIR:?set OUTPUT_DIR}"
: "${ASC_KEY_ID:?set ASC_KEY_ID}"
: "${ASC_ISSUER_ID:?set ASC_ISSUER_ID}"
: "${ASC_KEY_PATH:?set ASC_KEY_PATH}"

scripts="$(cd "$(dirname "$0")" && pwd)"

if [[ -n "${PROJECT:-}" && -z "${WORKSPACE:-}" ]]; then
	container=(-project "${PROJECT}")
elif [[ -n "${WORKSPACE:-}" && -z "${PROJECT:-}" ]]; then
	container=(-workspace "${WORKSPACE}")
else
	echo "error: set exactly one of PROJECT and WORKSPACE" >&2
	exit 2
fi

# only_one <folder> <pattern>: the one match, so that an earlier app's build in
# the same job is never signed, checked or uploaded in place of this one.
only_one() {
	local found
	found="$(find "$1" -maxdepth 1 -name "$2")"
	if [[ -z "${found}" || "${found}" == *$'\n'* ]]; then
		echo "error: expected one $2 in $1, found: ${found:-none}" >&2
		return 1
	fi
	echo "${found}"
}

auth=(
	-allowProvisioningUpdates
	-authenticationKeyID "${ASC_KEY_ID}"
	-authenticationKeyIssuerID "${ASC_ISSUER_ID}"
	-authenticationKeyPath "${ASC_KEY_PATH}"
)

settings=("CURRENT_PROJECT_VERSION=${BUILD_NUMBER}")
[[ -n "${MARKETING_VERSION:-}" ]] && settings+=("MARKETING_VERSION=${MARKETING_VERSION}")
while IFS= read -r line; do
	[[ -n "${line// /}" ]] && settings+=("${line}")
done <<<"${BUILD_SETTINGS:-}"

configuration="${CONFIGURATION:-Release}"
development_signing="${DEVELOPMENT_SIGNING:-true}"
validate_only="${VALIDATE_ONLY:-false}"
for flag in "${development_signing}" "${validate_only}"; do
	[[ "${flag}" == true || "${flag}" == false ]] || { echo "error: development-signing and validate-only take true or false, got '${flag}'" >&2; exit 2; }
done
mkdir -p "${OUTPUT_DIR}"
archive="${OUTPUT_DIR}/${SCHEME}.xcarchive"
export_dir="${OUTPUT_DIR}/export"

entitlements=""
if [[ "${development_signing}" == false ]]; then
	if [[ -z "${PROJECT:-}" ]]; then
		# xcodebuild lists every target, extensions included, only for a project.
		echo "error: development-signing=false needs project, not workspace, to check the extensions' entitlements" >&2
		exit 2
	fi
	xcodebuild -showBuildSettings -json "${container[@]}" -alltargets \
		-configuration "${configuration}" -sdk iphoneos "${settings[@]}" |
		"${scripts}/entitlements.py" extensions
	entitlements="$(xcodebuild -showBuildSettings -json "${container[@]}" -scheme "${SCHEME}" \
		-configuration "${configuration}" -destination generic/platform=iOS "${settings[@]}" archive |
		"${scripts}/entitlements.py" find)"
	[[ -n "${entitlements}" ]] || echo "==> ${SCHEME} has no entitlements file, so there are none to keep or check"
	settings+=("CODE_SIGNING_ALLOWED=NO")
	archive_auth=()
else
	archive_auth=("${auth[@]}")
fi

echo "==> archive ${SCHEME} (${configuration}, build ${BUILD_NUMBER}${MARKETING_VERSION:+, version ${MARKETING_VERSION}})"
xcodebuild archive \
	"${container[@]}" \
	-scheme "${SCHEME}" \
	-configuration "${configuration}" \
	-destination generic/platform=iOS \
	-archivePath "${archive}" \
	${archive_auth[@]+"${archive_auth[@]}"} \
	"${settings[@]}"

if [[ "${development_signing}" == false ]]; then
	app="$(only_one "${archive}/Products/Applications" '*.app')"
	nested="$(find "${app}" -mindepth 1 -name '*.app')"
	if [[ -n "${nested}" ]]; then
		echo "error: development-signing=false does not support App Clips or watch apps, whose entitlements it would drop: ${nested}" >&2
		exit 1
	fi
fi
if [[ -n "${entitlements}" ]]; then
	echo "==> ad hoc sign with ${entitlements}"
	codesign --force --sign - --entitlements "${entitlements}" "${app}"
fi

if [[ "${development_signing}" == false || "${validate_only}" == true ]]; then
	# Keep the export from uploading: the .ipa has to be checked or validated
	# first. Done after the archive, whose scripts may write the export options.
	cp "${EXPORT_OPTIONS}" "${OUTPUT_DIR}/ExportOptions.plist"
	EXPORT_OPTIONS="${OUTPUT_DIR}/ExportOptions.plist"
	plutil -replace destination -string export "${EXPORT_OPTIONS}"
fi
destination="$(/usr/libexec/PlistBuddy -c 'Print :destination' "${EXPORT_OPTIONS}" 2>/dev/null || echo export)"

echo "==> export"
xcodebuild -exportArchive \
	-archivePath "${archive}" \
	-exportOptionsPlist "${EXPORT_OPTIONS}" \
	-exportPath "${export_dir}" \
	"${auth[@]}"

ipa=""
if [[ "${destination}" != upload ]]; then
	ipa="$(only_one "${export_dir}" '*.ipa')"
fi
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
	echo "archive-path=${archive}" >>"${GITHUB_OUTPUT}"
	echo "ipa-path=${ipa}" >>"${GITHUB_OUTPUT}"
fi

if [[ -n "${entitlements}" ]]; then
	echo "==> check the exported app's entitlements"
	check="$(mktemp -d "${OUTPUT_DIR}/check.XXXXXX")"
	unzip -q "${ipa}" 'Payload/*' -d "${check}"
	app="$(only_one "${check}/Payload" '*.app')"
	codesign -d --entitlements - --xml "${app}" |
		"${scripts}/entitlements.py" check "${entitlements}"
fi

if [[ "${destination}" == upload ]]; then
	echo "==> uploaded by the export (destination=upload)"
else
	action=--upload-app
	[[ "${validate_only}" == true ]] && action=--validate-app
	echo "==> altool ${action} ${ipa}"
	# altool finds the key by name (AuthKey_<id>.p8) in API_PRIVATE_KEYS_DIR.
	API_PRIVATE_KEYS_DIR="$(dirname "${ASC_KEY_PATH}")" xcrun altool "${action}" \
		--type ios \
		--file "${ipa}" \
		--apiKey "${ASC_KEY_ID}" \
		--apiIssuer "${ASC_ISSUER_ID}"
fi

if [[ "${validate_only}" == true ]]; then
	echo "==> build ${BUILD_NUMBER} validated, not uploaded"
else
	echo "==> build ${BUILD_NUMBER} uploaded"
fi
