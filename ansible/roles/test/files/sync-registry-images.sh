#!/bin/bash

# Mirror the container images used by the OpenHPC CI into the local
# registry on the repo server. Pulling from ghcr.io is slow and not
# always possible from the compute nodes, the CI therefore rewrites
# ghcr.io/<namespace>/<image> to <repo>:5000/<namespace>/<image> when
# provisioning the compute nodes (see support_functions.sh).
#
# The images are copied as they are, only the registry is replaced:
#   ghcr.io/warewulf/warewulf-almalinux:10
# becomes
#   localhost:5000/warewulf/warewulf-almalinux:10
#
# ghcr.io is slow and unreliable from China, the images are pulled
# from a ghcr.io mirror instead. Set SOURCE=ghcr.io to pull directly.
#
# The images of the OpenCHAMI services are not listed here. The
# OpenCHAMI RPMs mirrored by sync-external-mirrors.sh name the images
# and their versions.
#
# sync-registry-images.timer runs this script once per day.

set -u -o pipefail

SOURCE="${SOURCE:-ghcr.nju.edu.cn}"
REGISTRY="${REGISTRY:-localhost:5000}"
MIRROR="${MIRROR:-/var/www/html/mirror}"

IMAGES=(
	ghcr.io/openchami/image-build:latest
	ghcr.io/warewulf/warewulf-almalinux:9
	ghcr.io/warewulf/warewulf-almalinux:10
	ghcr.io/warewulf/warewulf-openeuler:24.03
	ghcr.io/warewulf/warewulf-rockylinux:9
	ghcr.io/warewulf/warewulf-rockylinux:10
	# The OpenCHAMI recipe starts a registry and an S3 server on the SMS.
	docker.io/library/registry:latest
	docker.io/chrislusf/seaweedfs:4.50
)

# Print the images of the quadlets in the mirrored OpenCHAMI RPMs.
openchami_images() {
	local rpm

	for rpm in "${MIRROR}"/github.com/OpenCHAMI/release/releases/download/*/openchami-*.rpm; do
		[[ -f "${rpm}" ]] || continue
		rpm2cpio "${rpm}" | cpio --extract --to-stdout --quiet '*.container' 2>/dev/null
	done |
		sed -n 's/^Image=//p' |
		# An image without a registry, like "tokensmith:test", is built
		# locally and cannot be pulled.
		grep -E '^[^/]+\.[^/]+/' |
		sort -u
}

mapfile -t -O "${#IMAGES[@]}" IMAGES < <(openchami_images)

FAILED=0
for image in "${IMAGES[@]}"; do
	# skopeo copies the tag "latest" if the image has no tag.
	if [[ "${image##*/}" != *:* ]]; then
		image="${image}:latest"
	fi
	source="${image}"
	if [[ "${image}" == ghcr.io/* ]]; then
		source="${SOURCE}/${image#*/}"
	fi
	# strip the registry, keep namespace, name and tag
	destination="${REGISTRY}/${image#*/}"
	# A version tag always refers to the same image. Only "latest" has
	# to be copied again.
	if [[ "${image}" != *:latest ]] &&
		skopeo inspect --tls-verify=false "docker://${destination}" >/dev/null 2>&1; then
		continue
	fi
	echo "--> ${source} -> ${destination}"
	if ! skopeo copy --retry-times 3 --dest-tls-verify=false "docker://${source}" "docker://${destination}"; then
		echo "Copying ${source} failed" >&2
		FAILED=1
	fi
done

exit "${FAILED}"
