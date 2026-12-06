#!/bin/bash

# Mirror the downloads of the provisioners that are not part of OpenHPC
# (xCAT, Confluent, OpenCHAMI) to the repo server. The connection from
# the Huawei lab to xcat.org, hpc.lenovo.com and github.com is too
# unreliable to download from them during a CI run, and squid cannot
# cache HTTPS downloads.
#
# The mirror keeps the upstream path below the host name:
#   https://xcat.org/files/xcat/repos/yum/latest/xcat-core/
# becomes
#   http://<repo>/mirror/xcat.org/files/xcat/repos/yum/latest/xcat-core/
#
# The CI rewrites the URLs in the recipe accordingly (see
# support_functions.sh). The GPG keys are part of the mirrored
# directories and releases.
#
# Every tree is downloaded to ${MIRROR}/.staging first and only copied
# to ${MIRROR} after all of its files were downloaded completely. A
# failed download keeps the previous copy of the tree.
# ${MIRROR}/status.txt lists the result and the time of the last run
# for every tree.

set -u -o pipefail

MIRROR="${MIRROR:-/var/www/html/mirror}"
STAGING="${MIRROR}/.staging"
# Number of GitHub releases and Confluent versions to keep. The recipes
# pin versions that are older than the latest upstream release.
KEEP_RELEASES="${KEEP_RELEASES:-10}"
KEEP_CONFLUENT_VERSIONS="${KEEP_CONFLUENT_VERSIONS:-8}"
# OpenHPC only has xCAT recipes for EL 10. The Confluent recipes exist
# for EL 9 and EL 10.
XCAT_EL_VERSIONS="${XCAT_EL_VERSIONS:-10}"
CONFLUENT_EL_VERSIONS="${CONFLUENT_EL_VERSIONS:-9 10}"
ARCH="${ARCH:-$(uname -m)}"

case "${ARCH}" in
aarch64) GO_ARCH=arm64 ;;
x86_64) GO_ARCH=amd64 ;;
*)
	echo "Unsupported architecture ${ARCH}" >&2
	exit 1
	;;
esac

CURL=(curl --fail --silent --show-error --location --retry 5 --retry-all-errors --connect-timeout 60)
FAILED=0
STATUS=$(mktemp)
trap 'rm -f "${STATUS}"' EXIT

mkdir -p "${STAGING}"

# Copy the tree from the staging directory to the mirror and record the
# result. $1 is the path of the tree below the mirror, $2 is "ok" or
# "failed".
publish() {
	local tree="$1"
	local result="$2"

	if [[ "${result}" == "ok" ]]; then
		mkdir -p "${MIRROR}/${tree}"
		# rsync renames the new files into place at the end of the run.
		# A client never downloads a partially copied file.
		if ! rsync -a --delete-delay --delay-updates "${STAGING}/${tree}/" "${MIRROR}/${tree}/"; then
			result=failed
		fi
	fi
	if [[ "${result}" != "ok" ]]; then
		FAILED=1
	fi
	echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) ${result} ${tree}" | tee -a "${STATUS}"
}

# Download the file at the URL $1 to $2. The download is skipped when
# the upstream file is not newer than $2.
fetch() {
	local url="$1"
	local destination="$2"
	local condition=()
	local code

	if [[ -f "${destination}" ]]; then
		condition=(--time-cond "${destination}")
	fi
	# curl fails when the connection breaks before the complete file
	# was received. ${destination} is only replaced by a complete file.
	if ! code=$("${CURL[@]}" --remote-time "${condition[@]}" \
		--output "${destination}.part" --write-out '%{http_code}' "${url}"); then
		echo "Download of ${url} failed" >&2
		rm -f "${destination}.part"
		return 1
	fi
	if [[ "${code}" == "200" ]]; then
		mv "${destination}.part" "${destination}"
	else
		rm -f "${destination}.part"
	fi
}

# Download the files of the directory listing at the URL $1 and of its
# subdirectories to the directory $2.
mirror_directory() {
	local url="$1"
	local destination="$2"
	local listing name
	local result=0

	if ! listing=$("${CURL[@]}" "${url}"); then
		echo "Download of ${url} failed" >&2
		return 1
	fi
	mkdir -p "${destination}"
	# The listings also link to the parent directory and to sorted
	# views of the listing ("?C=N;O=D").
	while IFS= read -r name; do
		# The listings percent-encode characters like "~".
		name=$(printf '%b' "${name//%/\\x}")
		case "${name}" in
		SRPMS/ | openeuler*/) ;;
		*/)
			mirror_directory "${url}${name}" "${destination}/${name%/}" || result=1
			;;
		*)
			fetch "${url}${name}" "${destination}/${name}" || result=1
			;;
		esac
	done < <(grep -oE 'href="[^"]+"' <<<"${listing}" | cut -d'"' -f2 | grep -vE '^[?/.]|://')
	return "${result}"
}

# Mirror the directory listing at https://$1, which is a host name
# followed by a path with a trailing slash. Files that were deleted
# upstream stay in the mirror. The repository metadata no longer
# references such files.
mirror_tree() {
	local tree="${1%/}"
	local result=ok

	echo "--> https://${tree}/"
	if ! mirror_directory "https://${tree}/" "${STAGING}/${tree}"; then
		result=failed
	fi
	publish "${tree}" "${result}"
}

# Mirror the assets of the newest releases of the GitHub repository $1
# whose names match the regular expression $2.
mirror_github_releases() {
	local repository="$1"
	local pattern="$2"
	local tree="github.com/${repository}/releases/download"
	local result=ok
	local assets size url destination

	echo "--> https://github.com/${repository}/releases"
	if ! assets=$("${CURL[@]}" "https://api.github.com/repos/${repository}/releases?per_page=${KEEP_RELEASES}" |
		jq -r --arg pattern "${pattern}" \
			'.[] | .assets[] | select(.name | test($pattern)) | "\(.size) \(.browser_download_url)"') ||
		[[ -z "${assets}" ]]; then
		publish "${tree}" failed
		return
	fi

	while read -r size url; do
		destination="${STAGING}/${url#https://}"
		if [[ -f "${destination}" ]] && [[ "$(stat -c %s "${destination}")" == "${size}" ]]; then
			continue
		fi
		mkdir -p "$(dirname "${destination}")"
		# Release assets never change. A file with a different size is
		# the remainder of a broken download.
		rm -f "${destination}"
		if ! fetch "${url}" "${destination}" ||
			[[ "$(stat -c %s "${destination}")" != "${size}" ]]; then
			rm -f "${destination}"
			result=failed
		fi
	done <<<"${assets}"

	publish "${tree}" "${result}"
}

# Print the newest numbered Confluent versions, for example "26.7.2".
confluent_versions() {
	"${CURL[@]}" https://hpc.lenovo.com/yum/ |
		grep -oE 'href="[0-9]+\.[0-9.]+/"' |
		cut -d'"' -f2 |
		tr -d / |
		sort -V |
		tail -n "${KEEP_CONFLUENT_VERSIONS}"
}

for el in ${XCAT_EL_VERSIONS}; do
	mirror_tree "xcat.org/files/xcat/repos/yum/latest/xcat-dep/rh${el}/${ARCH}/"
done
mirror_tree xcat.org/files/xcat/repos/yum/latest/xcat-dep/common/
mirror_tree xcat.org/files/xcat/repos/yum/latest/xcat-core/

if versions=$(confluent_versions) && [[ -n "${versions}" ]]; then
	for version in latest ${versions}; do
		for el in ${CONFLUENT_EL_VERSIONS}; do
			# Not every Confluent version is built for every
			# distribution and architecture.
			if ! "${CURL[@]}" "https://hpc.lenovo.com/yum/${version}/el${el}/" 2>/dev/null |
				grep -q "href=\"${ARCH}/\""; then
				echo "--> hpc.lenovo.com/yum/${version}/ has no el${el}/${ARCH}, skipping"
				continue
			fi
			mirror_tree "hpc.lenovo.com/yum/${version}/el${el}/${ARCH}/"
		done
	done
else
	publish hpc.lenovo.com/yum failed
fi

# The release contains the RPM with the OpenCHAMI services and the GPG
# keys the RPM is signed with.
mirror_github_releases OpenCHAMI/release '.'
mirror_github_releases OpenCHAMI/ochami "_linux_${GO_ARCH}[.]rpm\$"

install -m 0644 "${STATUS}" "${MIRROR}/status.txt"

exit "${FAILED}"
