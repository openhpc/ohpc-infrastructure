#!/bin/bash
# shellcheck disable=SC2154

ERROR() {
	echo "[ERROR]: $1" >&2
	exit 1
}

show_CI_hosts() {
	test -z "${NODE_NAME}" && ERROR "Variable NODE_NAME not defined"
	test -z "${COMPUTE_HOSTS}" && ERROR "Variable COMPUTE_HOSTS not defined"
	test -z "${CI_CLUSTER}" && ERROR "Variable CI_CLUSTER not defined"

	echo "--> Cluster submaster host = ${NODE_NAME}"
	NUM_EXPECTED=$(echo "${COMPUTE_HOSTS}" | awk 'END{print NF}')
	echo "--> Num compute hosts      = ${NUM_EXPECTED}"
	echo "--> Assigned hosts         = ${COMPUTE_HOSTS}"
}

show_git_versions() {
	rev=$(git rev-parse HEAD)
	branch=$(git show -s --pretty=%d HEAD)
	echo "   --> branch =  $branch"
	echo "   --> sha1   =  $rev"
	echo " "
}

show_booted_os() {

	echo "Provisioned OS:"

	local osLocal=""

	if [ -e /etc/centos-release ]; then
		osLocal=$(cat /etc/centos-release)
	elif [ -e /etc/SuSE-release ]; then
		osLocal=$(grep "VERSION=" /etc/os-release | awk -F = '{print $2}' | tr -d '"')
		osLocal="SLES $osLocal"
	elif [ -e /etc/redhat-release ]; then
		osLocal=$(cat /etc/redhat-release)
	elif [ -e /usr/share/licenses/openSUSE-release ]; then
		osLocal=$(grep "PRETTY_NAME=" /etc/os-release | awk -F = '{print $2}' | tr -d '"')
	elif [ -e /etc/openEuler-release ]; then
		osLocal=$(cat /etc/openEuler-release)
	else
		ERROR "Unknown baseOS distribution"
	fi

	echo "--> $osLocal"
	echo " "
}

loop_command() {
	local retry_counter=0
	local max_retries=5

	while true; do
		((retry_counter += 1))
		if [ "${retry_counter}" -gt "${max_retries}" ]; then
			ERROR "Failed to run: $*"
		fi
		# shellcheck disable=SC2068
		$@ && break

		# In case it is a network error let's wait a bit.
		echo "Retrying attempt ${retry_counter}"
		sleep "${retry_counter}"
	done
}

show_pwd() {
	echo "Launching CI run test from directory $(pwd)"
	echo "--> OpenHPC revision       = $Version"
}

show_runtime_config() {
	test -z "${DISTRIBUTION}" && ERROR "Variable DISTRIBUTION not defined"

	echo " "
	echo "Requested runtime configuration parameters:"
	echo "--> DISTRIBUTION           = ${DISTRIBUTION}"
	echo "--> os_major               = ${os_major}"

	test -z "${Repo}" && ERROR "Variable Repo not defined"
	echo "--> Repo config            = ${Repo}"

	echo "--> SMS nodename           = ${SMS}"

	test -z "${Interactive}" && ERROR "Variable Interactive not defined"

	if [ "${Interactive}" != "true" ] && [ "${Interactive}" != "false" ]; then
		ERROR "Variable Interactive must be set to either true or false"
	fi

	echo "--> Interactive run        = ${Interactive}"
	echo "--> Enable long tests      = ${EnableLongTests}"
	echo "--> Num computes nodes     = ${NUM_EXPECTED}"
	echo "--> Root level tests       = ${RootLevelTests}"
	echo "--> User level tests       = ${UserLevelTests}"
	export num_computes=${NUM_EXPECTED}

	if [ "${InstallCluster}" != "true" ] && [ "${InstallCluster}" != "false" ]; then
		ERROR "Variable InstallCluster must be set to either true or false"
	fi

	echo "--> Install Cluster        = ${InstallCluster}"
	echo "--> Upgrade Test           = ${Upgrade}"

}

run_root_level_tests() {
	echo
	echo "Running Root-Level CMT tests"
	echo
	export PATH=/opt/ohpc/pub/utils/autotools/bin:$PATH

	cd "${TESTDIR}" || ERROR "Unable to access top level CMT test dir"

	export BATS_JUNIT_FORMAT=1
	export BATS_ENABLE_TIMING=1
	export BATS_JUNIT_GROUP="RootLevelTests"
	export AUTOMAKE_JUNIT_FILE=1

	# expose input vars to test env
	if [ -s "${inputFile}" ]; then
		# shellcheck disable=SC1090
		. "${inputFile}"
	fi

	localOptions=""

	if [ "$CI_CLUSTER" == "zeus" ]; then
		localOptions="--enable-lustre"
	fi

	if [ "$CI_CLUSTER" == "moontower" ]; then
		if echo "${DISTRIBUTION}" | grep -q centos; then
			localOptions="--enable-lustre"
		fi
	fi
	if [[ ${CI_CLUSTER} == "lenovo" ]]; then
		echo "disabling nagios and ipmitool tests on ${CI_CLUSTER} CI cluster"
		echo "ipmitool test already fixed in the git repository"
		sed -e "/TESTS  += nagios/d" -i admin/Makefile.am
		sed -e "/TESTS += ipmitool/d" -i oob/Makefile.am
		if [[ "${DISTRIBUTION}" == "leap15.3" ]]; then
			sed -e "s,-Sg,-Sng,g" -i /home/ohpc-test/tests/admin/clustershell
		fi
		if [[ "${DISTRIBUTION}" == "leap15.5" ]]; then
			sed -e "s,3.4,3.2a,g" -i /home/ohpc-test/tests/dev-tools/easybuild/EasyBuild
		fi
	fi

	if [ "${USER_TEST_OPTIONS}" != "" ]; then
		echo " "
		echo "adding ${USER_TEST_OPTIONS} to root tests"
		echo " "
		localOptions="${USER_TEST_OPTIONS} $localOptions"
	fi

	# using set here to be careful for argument quoting
	eval set -- "${localOptions}"
	./configure "$@" || ERROR "Unable to configure root-level tests"

	make -k check
	ROOT_STATUS=$?

	cd - >&/dev/null || ERROR "changing directory failed"
	return "${ROOT_STATUS}"
}

run_user_level_tests() {
	echo " "
	echo "Running User-Level CMT tests"
	echo " "

	export TEST_USER="ohpc-test"

	chown -R "$TEST_USER:" "/home/${TEST_USER}/tests" || ERROR "Unable to update perms for $TEST_USER"
	cd "${TESTDIR}" || ERROR "Unable to access top level test dir ($TESTDIR)"

	local config_opts=""

	if [ "${EnableLongTests}" == "true" ]; then
		config_opts="--enable-long"
	fi

	if [ "${EnableOneAPI}" == "true" ]; then
		config_opts="--enable-psxe $config_opts"
	fi

	if [ "${EnableArmCompiler}" == "true" ]; then
		config_opts="$config_opts --with-compiler-families='gnu12 arm1'"
	fi

	if [ "${USER_TEST_OPTIONS}" != "" ]; then
		echo " "
		echo "adding ${USER_TEST_OPTIONS} to user tests"
		echo " "
		config_opts="${USER_TEST_OPTIONS} $config_opts"
	fi

	if [[ ${CI_CLUSTER} == "huawei" ]]; then
		# Reduce the number of tests requiring internet access.
		# The network is very unreliable here.
		config_opts="$config_opts --disable-singularity --disable-charliecloud"
	fi

	# Build test-script for execution

	cat <<EOF >/tmp/user_integration_tests
#!/bin/bash
export BATS_ENABLE_TIMING=1
export BATS_JUNIT_FORMAT=1
export BATS_JUNIT_GROUP="UserLevelTests"
export AUTOMAKE_JUNIT_FILE=1
export CI_CLUSTER="$CI_CLUSTER"
# needed for singularity as /tmp is mounted with 'nodev'
export SINGULARITY_TMPDIR=/var/tmp

# needed for impi 2019.x to allow singleton execution on head node
export FI_PROVIDER=sockets
EOF

	# shellcheck disable=SC2153
	if [[ "${VERSION_MAJOR}" -lt 4 ]]; then
		echo "export PATH=/opt/ohpc/pub/utils/autotools/bin:\$PATH" >>/tmp/user_integration_tests
	fi

	if [[ ${CI_CLUSTER} == "linaro" ]]; then
		{
			echo "export FI_PROVIDER=\"tcp;ofi_rxm\""
			echo "export UCX_TLS=\"tcp\""
			#    echo "export UCX_NET_DEVICES=eth0,eth3" >> /tmp/user_integration_tests
			# update network setting after linaro data center re-location
			echo "export UCX_NET_DEVICES=eth3"
		} >>/tmp/user_integration_tests
	fi
	if [[ ${CI_CLUSTER} == "huawei" ]] && [[ "${DISTRIBUTION}" == "openEuler"* ]]; then
		echo "export UCX_NET_DEVICES=eth0,eth2" >>/tmp/user_integration_tests
	elif [[ ${CI_CLUSTER} == "huawei" ]]; then
		echo "export UCX_NET_DEVICES=enp125s0f0" >>/tmp/user_integration_tests
	fi
	if [ "${CI_CLUSTER}" == "lenovo" ] && [ "${enable_ib}" -eq 1 ]; then
		echo "export UCX_NET_DEVICES=mlx5_0:1" >>/tmp/user_integration_tests
		# Those tests are not working with Open MPI and InfiniBand currently.
		config_opts="$config_opts --disable-opencoarrays --disable-imb"
		config_opts="$config_opts --disable-superlu_dist"
		config_opts="$config_opts --disable-fftw"
		if [ "${RMS}" == "openpbs" ]; then
			config_opts="$config_opts --disable-mpi4py"
		fi
	fi

	if [ "${enable_nvidia_gpu_driver}" == "1" ]; then
		config_opts="$config_opts --enable-cuda"
	fi
	cat <<EOF >>/tmp/user_integration_tests

cd "$TESTDIR/" || exit 1
./configure $config_opts || exit 1
time make -k VERBOSE=1 check
EOF

	chmod 755 /tmp/user_integration_tests
	sudo -u "${TEST_USER}" -i /tmp/user_integration_tests

	USER_STATUS=$?
	cd - >&/dev/null || ERROR "changing directory failed"
	return "${USER_STATUS}"
}

# Print the URL of the first EPEL mirror in the mirror list for the
# distribution release and architecture of the SMS, for example
# "http://mirror.example.org/epel/9/Everything/aarch64/".
openchami_epel_mirror() {
	local version_id repo
	# shellcheck disable=SC1091,SC2153
	version_id=$(. /etc/os-release && echo "${VERSION_ID}")
	repo="epel-${version_id%%.*}"
	# EPEL has one repository for each minor release since EPEL 10.
	if ((${version_id%%.*} >= 10)); then
		repo="epel-${version_id}"
	fi
	curl --silent --show-error --fail --max-time 60 \
		"https://mirrors.fedoraproject.org/mirrorlist?repo=${repo}&arch=${Architecture}&protocol=http" |
		grep -m 1 '^http'
}

openchami_use_ci_repos() {
	# The recipe installs the released OpenHPC packages on the SMS and in
	# the compute image. The CI tests the packages from Factory or Staging.
	local VERSION_MINOR VERSION_MICRO
	VERSION_MINOR=$(echo "${Version}" | awk -F. '{print $2}')
	VERSION_MICRO=$(echo "${Version}" | awk -F. '{print $3}')
	if [[ "${Repo}" == "Factory" ]]; then
		if [[ "${VERSION_MINOR}" == "0" ]] && [ -z "${VERSION_MICRO}" ]; then
			# Switch host to Factory
			# shellcheck disable=SC2153
			sed -e "/ohpc-release/ s,dnf -y install.*ohpc-release.*rpm,dnf config-manager --add-repo http://obs.openhpc.community:82/OpenHPC${VERSION_MAJOR}:/${Version}:/Factory/${os_repo}/,g" -i "${recipeFile}"
			# Switch client to Factory
			sed -e '/ohpc-release/d' -i "${recipeFile}"
		else
			# Add Factory repo for host
			# shellcheck disable=SC2153
			sed -e "/Install OpenHPC ohpc-release/a dnf config-manager --add-repo http://obs.openhpc.community:82/OpenHPC${VERSION_MAJOR}:/${Version}:/Factory/${os_repo}/" -i "${recipeFile}"
			# Add Factory repo for client
			sed -e "/gpg:.*RPM-GPG-KEY-EPEL/a\\
  - alias: 'OpenHPC-Factory'\\
    url: 'http://obs.openhpc.community:82/OpenHPC${VERSION_MAJOR}:/${Version}:/Factory/${os_repo}/'\\
    gpg: 'http://obs.openhpc.community:82/OpenHPC${VERSION_MAJOR}:/${Version}:/Factory/${os_repo}/repodata/repomd.xml.key'" -i "${recipeFile}"
		fi
		# Add Factory repo for client
		sed -e "s,\(cmd: dnf config-manager --set-enabled crb\),\1 ; dnf config-manager --add-repo http://obs.openhpc.community:82/OpenHPC${VERSION_MAJOR}:/${Version}:/Factory/${os_repo}/; echo user_agent=curl >> /etc/dnf/dnf.conf,g" -i "${recipeFile}"
	elif [[ "${Repo}" == "Staging" ]]; then
		if [[ "${VERSION_MINOR}" == "0" ]] && [ -z "${VERSION_MICRO}" ]; then
			# Switch host and client RPM URLs to Staging
			sed -e "/x86_64/ s,repos.openhpc.community/OpenHPC/,repos.openhpc.community/.staging/OpenHPC/,g" -i "${recipeFile}"
			# Add Staging repo for client
			sed -e "/gpg:.*RPM-GPG-KEY-OpenHPC/a\\
  - alias: 'OpenHPC-staging'\\
    url: 'http://repos.openhpc.community/.staging/OpenHPC/${VERSION_MAJOR}/${os_repo}'\\
    gpg: 'file:///etc/pki/rpm-gpg/RPM-GPG-KEY-OpenHPC-${VERSION_MAJOR}'" -i "${recipeFile}"
		else
			# Add Staging repos for client (base + updates)
			sed -e "/gpg:.*RPM-GPG-KEY-OpenHPC/a\\
  - alias: 'OpenHPC-staging'\\
    url: 'http://repos.openhpc.community/.staging/OpenHPC/${VERSION_MAJOR}/${os_repo}'\\
    gpg: 'file:///etc/pki/rpm-gpg/RPM-GPG-KEY-OpenHPC-${VERSION_MAJOR}'\\
  - alias: 'OpenHPC-staging-updates'\\
    url: 'http://repos.openhpc.community/.staging/OpenHPC/${VERSION_MAJOR}/updates/${os_repo}'\\
    gpg: 'file:///etc/pki/rpm-gpg/RPM-GPG-KEY-OpenHPC-${VERSION_MAJOR}'" -i "${recipeFile}"
		fi
	fi
}

confluent_sync_repos_and_proxy() {
	# The compute nodes use the repository files, the dnf configuration
	# and the proxy settings of the SMS, which are already adapted to the
	# CI cluster.
	echo "CI Customization: Use repository and proxy settings from the SMS on the compute nodes"
	sed '/Add additional packages to compute image/a nodersync /etc/yum.repos.d/ compute:/etc/yum.repos.d/' -i "${recipeFile}"
	if [[ "${Repo}" == "Staging" ]]; then
		sed '/Install compute node base meta-package/a nodersync /etc/yum.repos.d/OpenHPC.repo compute:/etc/yum.repos.d/OpenHPC.repo' -i "${recipeFile}"
	fi
	sed '/ohpc_proxy:compute/a nodersync /etc/dnf/dnf.conf compute:/etc/dnf/dnf.conf' -i "${recipeFile}"
	sed '/ohpc_proxy:compute/a nodersync /etc/profile.d/proxy.sh compute:/etc/profile.d/proxy.sh' -i "${recipeFile}"
}

install_openHPC_cluster() {

	if [ ! -x "${recipeFile}" ]; then
		echo "Installation recipe not available locally (${recipeFile})"
		exit 1
	fi

	# Special CI modifications

	# SLES does not accept alias interfaces for dhcp (e.g. eth2:0). Amend
	# recipe to use underlying physical interface(s).

	if [[ $CI_CLUSTER == "hera" ]]; then

		if [[ $DISTRIBUTION == "sles12" || $DISTRIBUTION == "sles12sp1" || $DISTRIBUTION == "sles12sp2" ]]; then
			echo "CI Customization: setting DHCPD_INTERFACE=eth2 for sles on Hera"
			perl -pi -e 's/DHCPD_INTERFACE=\${sms_eth_internal}/DHCPD_INTERFACE=eth2/' "${recipeFile}"
		fi
	elif [[ $CI_CLUSTER == "moontower" ]]; then
		if [[ $DISTRIBUTION == "sles12" || $DISTRIBUTION == "sles12sp1" || $DISTRIBUTION == "sles12sp2" || $DISTRIBUTION == "sles12sp3" || $DISTRIBUTION == "sles12sp4" ]]; then
			echo "CI Customization: setting DHCPD_INTERFACE=eth2 for sles on Moontower"
			perl -pi -e 's/DHCPD_INTERFACE=\${sms_eth_internal}/DHCPD_INTERFACE=eth0/' "${recipeFile}"
		fi
	elif [[ $CI_CLUSTER == "huawei" ]]; then
		echo "CI Customization: PXE boot selection is not persistent"
		sed -e 's,ipmitool,ipmitool -E -I lanplus -H ${c_bmc[$i]} -U ${bmc_username} -P ${bmc_password} chassis bootdev pxe options=efiboot; ipmitool,g' -i "${recipeFile}"
		echo "CI Customization: switch to a local pypi mirror"
		pip config set global.index-url https://mirrors.aliyun.com/pypi/simple/
		if [ "${Provisioner}" == "warewulf" ]; then
			echo "CI Customization: console=tty0 breaks the compute nodes"
			sed '/dnf -y install ohpc-warewulf/a sed -e "s,# \\(database chunk size\\),\\1,g" -i /etc/warewulf/database.conf' -i "${recipeFile}"
			if [[ "${DISTRIBUTION}" == "leap"* ]]; then
				sed '/dnf -y install ohpc-warewulf/a sed -e "s,console=tty0,,g" -i /usr/lib/perl5/vendor_perl/*/Warewulf/Provision/Pxe.pm' -i "${recipeFile}"
			else
				sed '/dnf -y install ohpc-warewulf/a sed -e "s,console=tty0,,g" -i /usr/share/perl5/vendor_perl/Warewulf/Provision/Pxe.pm' -i "${recipeFile}"
			fi

		fi
		if [ "${Provisioner}" == "warewulf4" ]; then
			echo "CI Customization: Switch to http in repository definition"
			sed "/export CHROOT/a sed -i '/\\\/metalink?/ s/$/\\\&protocol=http/g' \$CHROOT/etc/yum.repos.d/*repo" -i "${recipeFile}"
			sed "/export CHROOT/a sed -i '/\\\/mirrorlist?/ s/$/\\\&protocol=http/g' \$CHROOT/etc/yum.repos.d/*repo" -i "${recipeFile}"
			echo "CI Customization: switch to local registry"
			sed '/dnf -y install ohpc-warewulf/a sed -e "s,console=tty0,,g" -i /usr/share/perl5/vendor_perl/Warewulf/Provision/Pxe.pm' -i "${recipeFile}"
			sed "s,ghcr.io/,ohpc-huawei-repo:5000/,g" -i "${recipeFile}"
			mkdir -p /root/.config/containers
			# wwctl rejects the version 1 format of registries.conf
			# ("[registries.insecure]") with "must be in v2 format".
			printf '[[registry]]\nlocation = "ohpc-huawei-repo:5000"\ninsecure = true\n' >/root/.config/containers/registries.conf
			echo "CI Customization: Use OpenHPC repository files from host"
			# shellcheck disable=SC2016
			sed '/Add OpenHPC base components to compute image/i /usr/bin/cp -vf /etc/yum.repos.d/OpenHPC*repo $CHROOT/etc/yum.repos.d' -i "${recipeFile}"
			if [[ "${os_repo}" == "EL_"* ]]; then
				# shellcheck disable=SC2016
				sed '/export CHROOT/a /usr/bin/cp -vf /etc/yum.repos.d/BaseOS*repo $CHROOT/etc/yum.repos.d' -i "${recipeFile}"
				# shellcheck disable=SC2016
				sed '/export CHROOT/a /usr/bin/cp -vf /etc/yum.repos.d/AppStream*repo $CHROOT/etc/yum.repos.d' -i "${recipeFile}"
			fi
			if [[ "${DISTRIBUTION}" == "rocky"* ]]; then
				# The repository files in the image still use the mirrorlist
				# service, which does not work from the Huawei lab. The files
				# on the SMS have been switched to a fixed mirror already.
				echo "CI Customization: Use Rocky repository files from host"
				# shellcheck disable=SC2016
				sed '/export CHROOT/a /usr/bin/cp -vf /etc/yum.repos.d/rocky*repo $CHROOT/etc/yum.repos.d' -i "${recipeFile}"
			fi
			if [[ "${DISTRIBUTION}" == "openEuler"* ]]; then
				sed "/export CHROOT/a sed -i 's,\\\(metalink\\\),#\\\1,g' \$CHROOT/etc/yum.repos.d/openEuler.repo" -i "${recipeFile}"
				sed "/export CHROOT/a sed -i 's,\\\(baseurl=http\\\)s,\\\1,g' \$CHROOT/etc/yum.repos.d/openEuler.repo" -i "${recipeFile}"
			fi
		fi
		if [ "${Provisioner}" == "confluent" ]; then
			confluent_sync_repos_and_proxy
		fi
		if [[ "${Provisioner}" == "confluent" ]] || [[ "${Provisioner}" == "openchami" ]] || [[ "${Provisioner}" == "xcat_state"* ]]; then
			# The connection to xcat.org, hpc.lenovo.com and github.com is
			# too unreliable to download from them during a CI run.
			# sync-external-mirrors.sh on ohpc-huawei-repo mirrors the
			# repositories, releases and GPG keys once per day.
			echo "CI Customization: Use the mirror of the provisioner downloads on ohpc-huawei-repo"
			curl --silent --show-error --max-time 30 http://ohpc-huawei-repo/mirror/status.txt || true
			sed -E "s,https://(xcat\.org|hpc\.lenovo\.com|github\.com/OpenCHAMI)/,http://ohpc-huawei-repo/mirror/\1/,g" -i "${recipeFile}"
			# The repository files installed by the xCAT-release and
			# lenovo-hpc-yum packages contain the upstream URLs.
			sed '/xCAT-release-latest\.noarch\.rpm$/a sed -e "s,https://xcat.org/,http://ohpc-huawei-repo/mirror/xcat.org/,g" -i /etc/yum.repos.d/xcat-*.repo' -i "${recipeFile}"
			sed '/lenovo-hpc-yum-.*\.rpm$/a sed -e "s,https://hpc.lenovo.com/,http://ohpc-huawei-repo/mirror/hpc.lenovo.com/,g" -i /etc/yum.repos.d/lenovo-hpc.repo' -i "${recipeFile}"
		fi
		if [ "${Provisioner}" == "openchami" ] && [ -n "${YUM_MIRROR_BASE}" ]; then
			# image-build installs the compute image from the repositories
			# in the recipe. dnf aborts the download from repo.almalinux.org,
			# dl.rockylinux.org and dl.fedoraproject.org in the Huawei lab
			# with "Operation too slow". The SMS installs its packages from
			# YUM_MIRROR_BASE. squid on the repo server only caches HTTP
			# downloads.
			echo "CI Customization: Use the distribution mirror of the SMS for the image build"
			sed -E -e "s,https://(repo\.almalinux\.org/almalinux|dl\.rockylinux\.org/pub/rocky)/,${YUM_MIRROR_BASE},g" -i "${recipeFile}"
			local epel_mirror
			if epel_mirror=$(openchami_epel_mirror); then
				echo "CI Customization: Use the EPEL mirror ${epel_mirror} for the image build"
				# The GPG keys are in the directory above the release
				# directory of the mirror.
				sed -E \
					-e "s,https://dl\.fedoraproject\.org/pub/epel/[^/]+/Everything/${Architecture}/,${epel_mirror},g" \
					-e "s,https://dl\.fedoraproject\.org/pub/epel/(RPM-GPG-KEY-),${epel_mirror%/*/Everything/*}/\1,g" \
					-i "${recipeFile}"
			else
				echo "CI Customization: No EPEL mirror found, the image build uses dl.fedoraproject.org"
			fi
		fi
		if [ "${Provisioner}" == "openchami" ]; then
			openchami_use_ci_repos
		fi
	elif [[ $CI_CLUSTER == "lenovo" ]]; then
		echo "CI Customization: PXE boot selection is not persistent"
		sed -e 's,ipmitool,ipmitool -E -I lanplus -H ${c_bmc[$i]} -U ${bmc_username} -P ${bmc_password} chassis bootdev pxe options=efiboot; ipmitool,g' -i "${recipeFile}"
		if [ "${PKG_MANAGER}" == "dnf" ]; then
			echo "CI Customization: Switch to curl as dnf user agent"
			# shellcheck disable=SC2016
			sed '/ohpc_proxy:head/a echo -e "[main]\\nuser_agent=curl" >> $CHROOT/etc/dnf/dnf.conf' -i "${recipeFile}"
			if [[ "${Provisioner}" != "xcat_state"* ]]; then
				# The xCAT provisioners set the user agent themselves
				# shellcheck disable=SC2016
				sed '/ohpc_proxy:compute/a echo -e "[main]\\nuser_agent=curl" >> $CHROOT/etc/dnf/dnf.conf' -i "${recipeFile}"
			fi
			# shellcheck disable=SC2016
			sed '/CHROOT install epel-release/a echo -e "[main]\\nuser_agent=curl" >> $CHROOT/etc/dnf/dnf.conf' -i "${recipeFile}"
		fi
		if [ "${Provisioner}" == "confluent" ]; then
			confluent_sync_repos_and_proxy
			echo "CI Customization: Switch to text mode installer (nouveau crashes otherwise)"
			local PROFILE
			PROFILE=$(grep "nodedeploy -n compute" "${recipeFile}" | cut -d\  -f 5)
			sed "/nodesetboot compute network/a sed -e 's;\\\\(initrd=distribution\\\\);\\\\1 modprobe.blacklist=nouveau,mlx5_ib,mlx5_core,mlx5_fwctl,mlxfw;g' -i /var/lib/confluent/public/os/${PROFILE}/boot.ipxe" -i "${recipeFile}"
		fi
		if [ "${Provisioner}" == "openchami" ]; then
			echo "CI Customization: Switch to curl as dnf user agent"
			sed -e "/DRACUT LOG/,/loglevel:/{/loglevel:/a\\
  - cmd: 'echo -e \"[main]\\\\nuser_agent=curl\" >> /etc/dnf/dnf.conf'
}" -i "${recipeFile}"
			echo "CI Customization: Switch to http in repository definition"
			sed -e "s,https://dl,http://dl,g" -i "${recipeFile}"
			openchami_use_ci_repos
		fi
		if [ "${Provisioner}" == "warewulf" ]; then
			# shellcheck disable=SC2016
			sed 's|#<<< ohpc_proxy:compute >>>#|rm -vf $CHROOT/etc/yum.repos.d/openEuler.repo|' -i "${recipeFile}"
		fi
		if [ "${Provisioner}" == "warewulf4" ]; then
			echo "CI Customization: Switch to http in repository definition"
			sed "/export CHROOT/a sed -i '/\\\/metalink?/ s/$/\\\&protocol=http/g' \$CHROOT/etc/yum.repos.d/*repo" -i "${recipeFile}"
			sed "/export CHROOT/a sed -i '/\\\/mirrorlist?/ s/$/\\\&protocol=http/g' \$CHROOT/etc/yum.repos.d/*repo" -i "${recipeFile}"
			echo "CI Customization: Switch to user_agent=curl"
			# shellcheck disable=SC2016
			sed '/export CHROOT/a echo  "user_agent=curl" >> $CHROOT/etc/dnf/dnf.conf' -i "${recipeFile}"
			echo "CI Customization: Use OpenHPC repository files from host"
			# The OpenHPC repository files on the SMS already point to
			# Factory or Staging, copying them into the image covers both.
			# shellcheck disable=SC2016
			sed '/Add OpenHPC base components to compute image/i /usr/bin/cp -vf /etc/yum.repos.d/OpenHPC*repo $CHROOT/etc/yum.repos.d' -i "${recipeFile}"
			if [[ "${DISTRIBUTION}" == "openEuler"* ]]; then
				# The repository file in the image uses the metalink
				# service. The file on the SMS has been switched to a
				# fixed mirror already.
				echo "CI Customization: Use openEuler repository file from host"
				# shellcheck disable=SC2016
				sed '/export CHROOT/a /usr/bin/cp -vf /etc/yum.repos.d/openEuler.repo $CHROOT/etc/yum.repos.d' -i "${recipeFile}"
			fi
		fi
		if [ "${enable_ib}" -eq 1 ] || [[ "${Provisioner}" == "warewulf"* ]]; then
			echo "CI Customization: Install opensm on compute node"
			# For warewulf stateless provisioning we need a way to install
			# opensm on one of the compute nodes. Current recipes quote
			# $CHROOT, older ones did not, so the quotes are optional.
			# shellcheck disable=SC2016
			sed -e 's,\(dnf -y --installroot="\?$CHROOT"\? groupinstall "InfiniBand Support"\),\1 ; dnf -y --installroot="$CHROOT" install opensm; chroot "$CHROOT" systemctl enable opensm,g' -i "${recipeFile}"
			# switch mellanox cards to InfiniBand mode: mstconfig -d 8a:00.0 set LINK_TYPE_P1=1
		fi
		if [[ "${Provisioner}" == "warewulf"* ]]; then
			echo "CI Customization: Do not configure IPoIB on the head node"
			# The Lenovo cluster only has InfiniBand cards in the compute
			# nodes. The nmcli add command spans two lines. The up command
			# is turned into a no-op so that the if block does not end up
			# empty.
			sed -e '/^nmcli connection add type infiniband/,+1 s/^/#/' -e 's/^nmcli connection up ipoib/true # &/' -i "${recipeFile}"
		fi
	else
		echo "No CI specialization"
	fi
	echo "DISTRIBUTION = $DISTRIBUTION"
	echo "CI_CLUSTER = $CI_CLUSTER"

	if [ "${Provisioner}" == "xcat_stateless" ]; then
		echo "CI Customization: Add proxy and user_agent=curl to the stateless xCAT image"
		# The chroot does not exist yet at the proxy marker, seed it before
		# genimage so that the proxy is known inside the image. The lines
		# are inserted before the marker as the marker itself is replaced
		# later with commands appending to the dnf.conf in the chroot.
		# shellcheck disable=SC2016
		sed '/ohpc_proxy:compute/i mkdir -p $CHROOT/etc/dnf $CHROOT/etc/profile.d' -i "${recipeFile}"
		if [ -e /etc/profile.d/proxy.sh ]; then
			# shellcheck disable=SC2016
			sed '/ohpc_proxy:compute/i cp -v /etc/profile.d/proxy.sh $CHROOT/etc/profile.d/proxy.sh' -i "${recipeFile}"
		fi
		if [ -n "${http_proxy}" ]; then
			sed "/ohpc_proxy:compute/i echo -e \"[main]\\\\nuser_agent=curl\\\\nproxy=${http_proxy}\" >> \$CHROOT/etc/dnf/dnf.conf" -i "${recipeFile}"
		else
			# shellcheck disable=SC2016
			sed '/ohpc_proxy:compute/i echo -e "[main]\\nuser_agent=curl" >> $CHROOT/etc/dnf/dnf.conf' -i "${recipeFile}"
		fi
		# genimage uses its own dnf configuration, /etc/dnf/dnf.conf is
		# not used. The user agent can only be set via the dnf command
		# genimage builds.
		sed "/ohpc_proxy:compute/i sed -i 's|--disablerepo=\\\\* \";|--disablerepo=* --setopt=user_agent=curl \";|' /opt/xcat/share/xcat/netboot/imgutils/imgutils.pm" -i "${recipeFile}"
		sed "/ohpc_proxy:compute/i grep -q 'user_agent=curl' /opt/xcat/share/xcat/netboot/imgutils/imgutils.pm" -i "${recipeFile}"
		if [ -n "${http_proxy}" ]; then
			# genimage runs under xcatd and does not see the proxy from the
			# environment of the recipe. The supported way is the #ENV: line
			# in the package list, genimage prefixes its dnf command with
			# it. No commas allowed, xCAT splits package lists on commas, so
			# no_proxy can only contain a single host.
			local OTHERPKGLIST
			OTHERPKGLIST=$(grep -o '/install/custom/netboot/[^ ]*/ohpc.otherpkgs.pkglist' "${recipeFile}" | head -1)
			sed "/ohpc_proxy:compute/i echo \"#ENV:https_proxy=${http_proxy} http_proxy=${http_proxy} no_proxy=\${sms_ip}#\" >> ${OTHERPKGLIST}" -i "${recipeFile}"
		fi
		echo "CI Customization: Switch to http in repository definition"
		# The repository files are copied into the image after genimage.
		sed "/cp \/etc\/yum.repos.d\/epel\*.repo/a sed -i '/\\\/metalink?/ s/$/\\\&protocol=http/g' \$CHROOT/etc/yum.repos.d/*repo" -i "${recipeFile}"
		sed "/cp \/etc\/yum.repos.d\/epel\*.repo/a sed -i '/\\\/mirrorlist?/ s/$/\\\&protocol=http/g' \$CHROOT/etc/yum.repos.d/*repo" -i "${recipeFile}"
	fi

	if [ "${Provisioner}" == "xcat_stateful" ]; then
		echo "CI Customization: Add proxy and user_agent=curl to the stateful xCAT nodes"
		# The nodes are installed from the local xCAT tree, the OpenHPC
		# packages are installed by the otherpkgs postbootscript at the
		# first boot. Run a postscript during the installation to set the
		# proxy and the dnf user agent on the nodes before otherpkgs runs.
		{
			echo '#!/bin/sh'
			echo '# OpenHPC CI customization -- proxy and dnf settings for the compute nodes'
			if [ -e /etc/profile.d/proxy.sh ]; then
				echo "cat > /etc/profile.d/proxy.sh << 'EOF'"
				cat /etc/profile.d/proxy.sh
				echo "EOF"
			fi
			if [ -n "${http_proxy}" ]; then
				echo "echo proxy=${http_proxy} >> /etc/dnf/dnf.conf"
			fi
			echo "echo user_agent=curl >> /etc/dnf/dnf.conf"
			echo "echo max_parallel_downloads=10 >> /etc/dnf/dnf.conf"
			echo "echo debuglevel=1 >> /etc/dnf/dnf.conf"
		} >/root/ohpc-ci-proxy
		chmod 0755 /root/ohpc-ci-proxy
		# Inserted before the marker as the marker itself is replaced later.
		sed '/ohpc_proxy:compute/i cp /root/ohpc-ci-proxy /install/postscripts/ohpc-ci-proxy' -i "${recipeFile}"
		sed '/ohpc_proxy:compute/i chdef compute -p postscripts=ohpc-ci-proxy' -i "${recipeFile}"
	fi

	if [[ "${Provisioner}" == "xcat_state"* ]]; then
		echo "CI Customization: Switch to http in the otherpkgdir repositories"
		# genimage (stateless) and the otherpkgs postbootscript on the nodes
		# (stateful) install the OpenHPC packages from the otherpkgdir URLs.
		sed -e '/otherpkgdir="/,/"$/ s,https://,http://,g' -i "${recipeFile}"
		VERSION_MINOR=$(echo "${Version}" | awk -F. '{print $2}')
		VERSION_MICRO=$(echo "${Version}" | awk -F. '{print $3}')
		if [[ "${Repo}" == "Factory" ]]; then
			echo "CI Customization: Add Factory repository to otherpkgdir"
			# shellcheck disable=SC2153
			sed -e "/otherpkgdir=\"/,/\"$/ s|/\"$|/,http://obs.openhpc.community:82/OpenHPC${VERSION_MAJOR}:/${Version}:/Factory/${os_repo}/\"|" -i "${recipeFile}"
		elif [[ "${Repo}" == "Staging" ]]; then
			echo "CI Customization: Add Staging repository to otherpkgdir"
			if [[ "${VERSION_MINOR}" == "0" ]] && [ -z "${VERSION_MICRO}" ]; then
				# Initial release, the release repository does not exist yet
				sed -e "s,repos.openhpc.community/OpenHPC/,repos.openhpc.community/.staging/OpenHPC/,g" -i "${recipeFile}"
			else
				sed -e "/otherpkgdir=\"/,/\"$/ s|/\"$|/,http://repos.openhpc.community/.staging/OpenHPC/${VERSION_MAJOR}/${os_repo}/,http://repos.openhpc.community/.staging/OpenHPC/${VERSION_MAJOR}/updates/${os_repo}/\"|" -i "${recipeFile}"
			fi
		fi
	fi

	if [ "${PKG_MANAGER}" == "dnf" ]; then
		echo "CI Customization: Speed up dnf and reduce log noise"
		echo "max_parallel_downloads=10" >>/etc/dnf/dnf.conf
		echo "debuglevel=1" >>/etc/dnf/dnf.conf
		if [ "${Provisioner}" != "xcat_stateful" ]; then
			# There is no chroot with xcat_stateful, the nodes are
			# configured by the ohpc-ci-proxy postscript instead.
			# shellcheck disable=SC2016
			sed 's|#<<< ohpc_proxy:compute >>>#|echo "max_parallel_downloads=10" >> $CHROOT/etc/dnf/dnf.conf\necho "debuglevel=1" >> $CHROOT/etc/dnf/dnf.conf|' -i "${recipeFile}"
		fi
		# shellcheck disable=SC2016
		sed '/CHROOT install epel-release/a echo "install_weak_deps=1" >> $CHROOT/etc/dnf/dnf.conf' -i "${recipeFile}"
		# shellcheck disable=SC2016
		sed '/CHROOT install epel-release/a echo "max_parallel_downloads=10" >> $CHROOT/etc/dnf/dnf.conf\necho "debuglevel=1" >> $CHROOT/etc/dnf/dnf.conf' -i "${recipeFile}"
	fi

	if [ "${PKG_MANAGER}" == "zypper" ]; then
		# Metalink causes zypper to use partial/range downloads which
		# breaks caching in the squid proxy.
		echo "CI Customization: Speed up zypper and disable metalink"
		echo "download.max_concurrent_connections = 10" >>/etc/zypp/zypp.conf
		echo "download.use_metalink = false" >>/etc/zypp/zypp.conf
		# shellcheck disable=SC2016
		sed 's|#<<< ohpc_proxy:compute >>>#|echo "download.max_concurrent_connections = 10" >> $CHROOT/etc/zypp/zypp.conf\necho "download.use_metalink = false" >> $CHROOT/etc/zypp/zypp.conf|' -i "${recipeFile}"
	fi

	if [ "${EnableArmCompiler}" == "true" ]; then
		# enable local ARM1 repository
		sed -e "s,install arm1-compilers-devel-ohpc,install --enablerepo=ARM1 arm1-compilers-devel-ohpc,g" -i "${recipeFile}"
	fi
	# -------------------
	# Run install recipe
	# -------------------

	export OHPC_INPUT_LOCAL="${inputFile}"

	bash -x "${recipeFile}" || ERROR "Failed to run: ${recipeFile}"

	if [ "${Provisioner}" == "confluent" ]; then
		# Activate latest updates and reboot
		/opt/confluent/bin/nodepower compute boot
	fi

	wait_for_computes

	# Verify we have all the expected hosts available

	echo
	echo "[Running compute nodes tests]"
	cp "${CWD}/computes_installed.bats" .
	if ! BATS_REPORT_FILENAME=computes_installed.log.xml ./computes_installed.bats; then
		# shellcheck disable=SC2034
		status=1
	fi
}

post_install_cmds() {
	# expose input vars to test env
	if [ -s "${inputFile}" ]; then
		# shellcheck disable=SC1090
		. "${inputFile}"
	fi

	if [ "${Provisioner}" == "confluent" ]; then
		# MANPATH is not correctly setup and breaks our tests
		sed "/MANPATH/d" -i /etc/profile.d/confluent_env.sh
	fi

	echo "Installing test-ohpc RPM"
	install_package test-suite-ohpc

	echo "Syncing user credentials"
	if [ "${Provisioner}" == "warewulf" ]; then
		wwsh file sync
		local_sleep 10
	elif [[ "${Provisioner}" == "xcat"* ]]; then
		local_sleep 1
		/opt/xcat/bin/updatenode compute -F
	elif [ "${Provisioner}" == "openchami" ]; then
		sed -e "/UserKnownHostsFile/d" -i /root/.ssh/config
		pdcp -w "${compute_prefix}"[1-"${num_computes}"] /etc/passwd /etc/passwd
		pdsh -w "${compute_prefix}[1-${num_computes}]" "sudo sed -i '/^account[[:space:]]\+required[[:space:]]\+pam_unix.so/ { /broken_shadow/! s/$/ broken_shadow/ }' /etc/pam.d/password-auth"
	elif [ "${Provisioner}" == "confluent" ]; then
		local_sleep 1
		/opt/confluent/bin/nodeapply -F compute
	elif [ "${Provisioner}" == "warewulf4" ]; then
		wwctl overlay build
		local_sleep 10
	else
		ERROR "Unknown provisioner type -> ${Provisioner}"
	fi

	# This test does not seem to really work. Disable it.
	sed '/warewulf-ipmi-ohpc/a skip "broken"' -i /home/ohpc-test/tests/oob/warewulf-ipmi

	# confirm we have the ohpc-test user...the wwgetfiles above could
	# potentially have failed if it was already spawned from crontab. So,
	# we retry if the test account is not available.
	#
	# wwgetfiles from default crontab entry should be no more than ~180
	# secs

	waittime=10

	for i in $(seq 1 20); do
		echo "Check #$i for ohpc-test account"
		koomie_cf -x "$compute_prefix\d+" id ohpc-test | grep "no such user"
		# shellcheck disable=SC2181
		if [ $? -eq 0 ]; then
			echo "----> sleeping for ${waittime} secs"
			local_sleep "${waittime}"
			if [ "${Provisioner}" == "warewulf" ]; then
				koomie_cf -x "$compute_prefix\d+" /warewulf/bin/wwgetfiles
			elif [[ "${Provisioner}" == "xcat"* ]]; then
				/opt/xcat/bin/updatenode compute -F
			elif [ "${Provisioner}" == "confluent" ]; then
				/opt/confluent/bin/nodeapply -F compute
			fi
		else
			echo "--> ohpc-test account present"
			break
		fi
	done

	if [[ "${DISTRIBUTION}" == "openEuler_22.03" ]]; then
		# Point to newer version of the java binary.
		# Without this Jenkins does not work.
		update-alternatives --set java \
			"$(rpm -ql java-11-openjdk-headless | grep -E 'bin/java$')"
		# needed to make valgrind work
		install_package glibc-debuginfo
	fi
	if [ "${RMS}" == "slurm" ]; then
		install_package slurm-sview-ohpc
	fi
	if [[ "${Architecture}" == "x86_64" && "${VERSION_MAJOR}" != "2" ]]; then
		install_package ohpc-gnu16-mvapich2-parallel-libs
	fi
	if [[ "${VERSION_MAJOR}" == "2" ]]; then
		# Needed for easybuild test
		install_package ncurses-devel
	fi
	# shellcheck disable=SC2153
	if [[ "${VERSION_MAJOR}" == "2" ]]; then
		# The other release branches have switched to bats native junit results
		if [[ "${os_repo}" == "EL_"* ]]; then
			# Available from EPEL 8 and 9
			install_package perl-XML-Generator
		else
			local CPAN
			if [[ "${DISTRIBUTION}" == "leap"* ]]; then
				CPAN="perl-App-cpanminus"
			else
				CPAN="perl-CPAN"
			fi
			install_package "${CPAN}"
			# needed for the test-suite as long as openEuler and Leap
			# do not have the RPM.
			cpan -Tfi XML::Generator >>/root/cpan.log 2>&1
		fi
	fi

	if [[ "${DISTRIBUTION}" == "leap"* ]] && [[ ${CI_CLUSTER} == "huawei" ]]; then
		echo "Syncing time on compute nodes"
		pdsh -w "${compute_prefix}"[1-"${num_computes}"] "chronyc -m 'burst 3/3' 'makestep 0.1 3'"
	fi

	# Pre-stage EasyBuild source tarballs to avoid download failures
	# when upstream mirrors are unstable
	if [ -d /tmp/easybuild ]; then
		local EB_VERSION
		EB_VERSION=$(rpm -q --queryformat '%{version}' EasyBuild-ohpc 2>/dev/null)
		if [ -n "${EB_VERSION}" ]; then
			local EB_SOURCEPATH
			EB_SOURCEPATH="/opt/ohpc/pub/libs/easybuild/${EB_VERSION}/easybuild/easyconfigs"
			echo "Pre-staging EasyBuild source tarballs to ${EB_SOURCEPATH}"
			cp -a /tmp/easybuild/* "${EB_SOURCEPATH}/"
		else
			echo "WARNING: Could not determine EasyBuild version, skipping source pre-staging"
		fi
	fi
}

gen_localized_inputs() {
	local MAPFILE
	local GEN_INPUTS
	MAPFILE="${CWD}/${CI_CLUSTER}.mapping"

	echo "bmc_password=${IPMI_PASSWORD}" >>"${MAPFILE}"

	GEN_INPUTS="perl ${CWD}/gen_inputs.pl \
		-i $inputTemplate \
		-o $inputFile \
		${MAPFILE}"
	if ! ${GEN_INPUTS}; then
		ERROR "Unable to generate localized input file"
	fi
	if [ "${EnableArmCompiler}" == "true" ]; then
		sed -i -e "s/enable_arm1_packages:-0/enable_arm1_packages:-1/" "${inputFile}"
	fi

	if [ "${EnableOneAPI}" == "true" ]; then
		sed -i -e "s/enable_intel_packages:-0/enable_intel_packages:-1/" "${inputFile}"
	fi

	if [[ "${DISTRIBUTION}" == "leap15.3" ]]; then
		# bats on leap 15.3 is too old. Just skip this.
		return
	fi

	echo
	echo "[Running SMS tests]"
	cp "${CWD}/sms_installed.bats" .
	if ! BATS_REPORT_FILENAME=sms_installed.log.xml ./sms_installed.bats; then
		# shellcheck disable=SC2034
		status=1
	fi
	echo
}

pre_install_cmds() {
	if [ -s "${inputFile}" ]; then
		# shellcheck disable=SC1090
		. "${inputFile}"
	fi
	if [[ "${Provisioner}" == "confluent" ]] || [[ "${Provisioner}" == "xcat_state"* ]]; then
		echo "Downloading ISO image for compute nodes installation $(basename "${iso_path}")"
		# The recipe downloads the ISO from the distribution if the file
		# iso_path does not exist.
		if ! curl --silent --show-error --fail --location \
			--output "${iso_path}" \
			"http://${REPO_SERVER}/$(basename "${iso_path}")"; then
			ERROR "Downloading $(basename "${iso_path}") from ${REPO_SERVER} failed"
		fi
	fi
	if [[ "${DISTRIBUTION}" == "leap"* ]] && [[ ${CI_CLUSTER} == "huawei" ]]; then
		sed -e "s,download.opensuse.org/,mirrors.nju.edu.cn/opensuse/,g" -i /etc/zypp/repos.d/*repo
	fi
	"${PKG_MANAGER}" "${YES}" update

	if [ -n "${overwrite_rpm}" ]; then
		rpm -Uhv "${overwrite_rpm}" --force
	fi

	if [ "${Provisioner}" == "openchami" ]; then
		((n_c = num_computes - 1))
		for j in $(seq 0 "${n_c}"); do
			echo "Updating /etc/hosts to have koomie_cf compatible entries"
			echo "${c_ip[$j]} ${c_name[$j]}.localdomain ${c_name[$j]}" >>/etc/hosts
		done
	fi

	if [ "${Provisioner}" == "warewulf4" ]; then
		# warewulf4 only configures SSH keys if there is no
		# /root/.ssh/cluster and /root/.ssh/config
		# warewulf3, however, expects SSH keys in /root/.ssh/cluster*
		rm -f /root/.ssh/cluster*
	fi

	if [[ ("${DISTRIBUTION}" == "rocky"* || "${DISTRIBUTION}" == "almalinux"*) ]] && [[ "${Architecture}" == "aarch64" ]]; then
		# On Rocky 9.2 on aarch64 there were errors like
		# "(Got a packet bigger than 'max_allowed_packet' bytes)".
		# This tries to fix that error:
		mkdir -p /etc/my.cnf.d/
		echo -e "[mysqld]\nmax_allowed_packet=1G\n" \
			>/etc/my.cnf.d/max-allowed-packet.cnf
	fi

	if command -v setenforce &>/dev/null; then
		setenforce 0
	fi

	# Ensure compute nodes are powered on before provisioning. Some
	# recipes use "ipmitool power reset" which fails if the node is
	# already powered off.
	((n_c = num_computes - 1))
	for j in $(seq 0 "${n_c}"); do
		echo "Telling BMC ${c_bmc[$j]} to power on"
		ipmitool -E -I lanplus -H "${c_bmc[$j]}" -U "${bmc_username}" -P "${bmc_password}" power on
	done
}

install_doc_rpm() {
	if [[ "${os_repo}" == "EL_"* ]]; then
		if [ "${Provisioner}" == "confluent" ] || [ "${Provisioner}" == "warewulf4" ]; then
			# Those packages are needed but pulled in by warewulf.
			# For confluent an extra step is needed. Works only on EL9.
			install_package perl-File-Copy perl-Log-Log4perl perl-Config-IniFiles
		fi
	fi

	# Starting with OpenHPC 4.1, docs-ohpc is only built for EL_10.
	# Starting with OpenHPC 3.1, docs-ohpc is only built for EL_9.
	# When using the Factory repository on other distributions,
	# download the noarch RPM from the appropriate Factory repository
	# and install it locally.
	local DOCS_EL=""
	if [[ "${Repo}" == "Factory" ]]; then
		if [[ "${os_repo}" != "EL_10" ]] &&
			{ [[ "${VERSION_MAJOR}" -eq 4 && "${VERSION_MINOR}" -ge 1 ]] ||
				[[ "${VERSION_MAJOR}" -gt 4 ]]; }; then
			DOCS_EL="EL_10"
		elif [[ "${os_repo}" != "EL_9" ]] &&
			[[ "${VERSION_MAJOR}" -eq 3 && "${VERSION_MINOR}" -ge 1 ]]; then
			DOCS_EL="EL_9"
		fi
	fi

	if [[ -n "${DOCS_EL}" ]]; then
		local DOCS_REPO_URL
		DOCS_REPO_URL="http://obs.openhpc.community:82/OpenHPC${VERSION_MAJOR}:/${Version}:/Factory/${DOCS_EL}/"
		echo "docs-ohpc is only built for ${DOCS_EL}, downloading from ${DOCS_REPO_URL}"
		if [[ "${DISTRIBUTION}" == "leap"* ]]; then
			zypper --non-interactive addrepo \
				--no-gpgcheck "${DOCS_REPO_URL}" ohpc-docs-temp
			loop_command zypper --non-interactive refresh ohpc-docs-temp
			zypper --non-interactive --no-gpg-checks install \
				--from ohpc-docs-temp docs-ohpc ||
				ERROR "Unable to install docs-ohpc"
			zypper --non-interactive removerepo ohpc-docs-temp
		else
			local DOCS_TMPDIR
			DOCS_TMPDIR=$(mktemp -d)
			loop_command dnf download -y \
				--repofrompath="ohpc-docs-temp,${DOCS_REPO_URL}" \
				--disablerepo='*' \
				--downloaddir="${DOCS_TMPDIR}" \
				--setopt="ohpc-docs-temp.gpgcheck=0" \
				docs-ohpc
			"${PKG_MANAGER}" "${YES}" install "${DOCS_TMPDIR}"/docs-ohpc*.rpm ||
				ERROR "Unable to install docs-ohpc"
			rm -rf "${DOCS_TMPDIR}"
		fi
	else
		install_package docs-ohpc
	fi

	if [ -n "${overwrite_rpm}" ]; then
		rpm -Uhv "${overwrite_rpm}" --force
	fi
}

install_package() {
	"${PKG_MANAGER}" "${YES}" install "$@" || ERROR "Unable to install $*"
}

local_sleep() {
	local i
	echo -n "Sleeping "
	for i in $(seq "$1" -1 1); do
		echo -n "${i} "
		sleep 1
	done
	echo "done"
}

wait_for_computes() {
	if [ -s "${inputFile}" ]; then
		# shellcheck disable=SC1090
		. "${inputFile}"
	fi
	set -x
	# Sometimes the compute nodes take longer to appear than the
	# waittime specified in the recipe.
	CHECK_COMMAND=(koomie_cf -x "${compute_prefix}\\d+" cat /proc/uptime)
	waittime=20
	local not_ready
	not_ready=1
	local retry_counter
	local retry_counter_max
	retry_counter=0
	retry_counter_max=30

	for i in $(seq 90 -1 1); do
		echo "Waiting for compute nodes to get ready ($i)"
		koomie_cf -x "${compute_prefix}\\d+" cat /proc/uptime
		if ! "${CHECK_COMMAND[@]}" | grep -E '(down|password|refused|booting|route|closed|disconnect|authenticity)'; then
			echo "All compute nodes are ready"
			not_ready=0
			break
		fi
		((retry_counter += 1))
		if [ "${retry_counter}" -gt "${retry_counter_max}" ]; then
			retry_counter=0
			((n_c = num_computes - 1))
			for j in $(seq 0 "${n_c}"); do
				echo "Telling BMC ${c_bmc[$j]} to try another reboot"
				if [[ $CI_CLUSTER == "lenovo" ]]; then
					ipmitool -E -I lanplus -H "${c_bmc[$j]}" -U "${bmc_username}" -P "${bmc_password}" chassis bootdev pxe options=efiboot
				fi
				ipmitool -E -I lanplus -H "${c_bmc[$j]}" -U "${bmc_username}" -P "${bmc_password}" power off
				local_sleep 5
				ipmitool -E -I lanplus -H "${c_bmc[$j]}" -U "${bmc_username}" -P "${bmc_password}" power on
			done
		fi
		local_sleep "${waittime}"
	done

	if [ "${not_ready}" -eq 1 ]; then
		ERROR "Not all compute nodes ready"
	fi

	if [[ $CI_CLUSTER == "lenovo" ]]; then
		# This is mainly necessary for confluent statefull provisioning
		pdsh -w "${compute_prefix}"[1-"${num_computes}"] systemctl disable --now firewalld
	fi

	# Nothing sets enable_roce yet. An option of run-ci.sh for tests over
	# RoCE has to export enable_roce=1, as --infiniband does for enable_ib.
	if [[ $CI_CLUSTER == "huawei" ]] && [ "${enable_roce:-0}" -eq 0 ]; then
		# The huawei nodes have HiSilicon RoCE devices. libfabric probes
		# every RDMA device when Open MPI starts. libhns of rdma-core 41.0
		# on openEuler 22.03 sometimes aborts in that probe with "double
		# free or corruption". hns_roce_hw_v2 uses ib_uverbs and ib_core,
		# so it has to be removed before the block below removes them.
		echo "blacklist hns_roce_hw_v2" >/etc/modprobe.d/disable-roce.conf
		rmmod hns_roce_hw_v2 || true
		pdsh -w "${compute_prefix}"[1-"${num_computes}"] 'echo "blacklist hns_roce_hw_v2" >/etc/modprobe.d/disable-roce.conf'
		pdsh -w "${compute_prefix}"[1-"${num_computes}"] rmmod hns_roce_hw_v2
	fi

	if [[ $CI_CLUSTER == "lenovo" || $CI_CLUSTER == "huawei" ]]; then
		if [ "${enable_ib:-0}" -eq 0 ]; then
			# Disable IB. On huawei only one compute node has a ConnectX-6 Dx;
			# its RDMA device makes the transport selection of Open MPI
			# asymmetric between the nodes and multi-node jobs hang.
			printf "blacklist %s\n" mlx5_ib mlx5_core mlx5_fwctl mlxfw rdma_cm ib_ipoib rpcrdma ib_srpt iw_cm ib_iser ib_umad ib_isert rdma_ucm ib_uverbs qedr ib_cm ib_core >/etc/modprobe.d/disable-ib.conf
			rmmod mlx5_ib mlx5_core mlx5_fwctl mlxfw rdma_cm ib_ipoib rpcrdma ib_srpt iw_cm ib_iser ib_umad ib_isert rdma_ucm ib_uverbs qedr ib_cm ib_core || true
			rmmod mlx5_ib mlx5_core mlx5_fwctl mlxfw rdma_cm ib_ipoib rpcrdma ib_srpt iw_cm ib_iser ib_umad ib_isert rdma_ucm ib_uverbs qedr ib_cm ib_core || true
			rmmod mlx5_ib mlx5_core mlx5_fwctl mlxfw rdma_cm ib_ipoib rpcrdma ib_srpt iw_cm ib_iser ib_umad ib_isert rdma_ucm ib_uverbs qedr ib_cm ib_core || true
			pdsh -w "${compute_prefix}"[1-"${num_computes}"] 'printf "blacklist %s\n" mlx5_ib mlx5_core mlx5_fwctl mlxfw rdma_cm ib_ipoib rpcrdma ib_srpt iw_cm ib_iser ib_umad ib_isert rdma_ucm ib_uverbs qedr ib_cm ib_core > /etc/modprobe.d/disable-ib.conf'
			pdsh -w "${compute_prefix}"[1-"${num_computes}"] rmmod mlx5_ib mlx5_core mlx5_fwctl mlxfw rdma_cm ib_ipoib rpcrdma ib_srpt iw_cm ib_iser ib_umad ib_isert rdma_ucm ib_uverbs qedr ib_cm ib_core
			pdsh -w "${compute_prefix}"[1-"${num_computes}"] rmmod mlx5_ib mlx5_core mlx5_fwctl mlxfw rdma_cm ib_ipoib rpcrdma ib_srpt iw_cm ib_iser ib_umad ib_isert rdma_ucm ib_uverbs qedr ib_cm ib_core
			pdsh -w "${compute_prefix}"[1-"${num_computes}"] rmmod mlx5_ib mlx5_core mlx5_fwctl mlxfw rdma_cm ib_ipoib rpcrdma ib_srpt iw_cm ib_iser ib_umad ib_isert rdma_ucm ib_uverbs qedr ib_cm ib_core
		fi
	fi

	if [ "${Provisioner}" == "warewulf4" ]; then
		wwctl overlay build
		local_sleep 10
		# Mount all NFS. That sometimes fails.
		pdsh -w "${compute_prefix}"[1-"${num_computes}"] mount -t nfs -a
	elif [ "${Provisioner}" == "warewulf" ]; then
		wwsh file sync
		local_sleep 10
	elif [[ "${Provisioner}" == "xcat"* ]]; then
		/opt/xcat/bin/updatenode compute -F
	elif [ "${Provisioner}" == "confluent" ]; then
		/opt/confluent/bin/nodeshell compute setenforce 0
	elif [ "${Provisioner}" == "openchami" ]; then
		sed -e "/UserKnownHostsFile/d" -i /root/.ssh/config
		pdsh -w "${compute_prefix}[1-${num_computes}]" "sudo sed -i '/^account[[:space:]]\+required[[:space:]]\+pam_unix.so/ { /broken_shadow/! s/$/ broken_shadow/ }' /etc/pam.d/password-auth"
	fi

	if [ "${RMS}" == "slurm" ]; then
		pdsh -w "${compute_prefix}"[1-"${num_computes}"] systemctl restart munge
		pdsh -w "${compute_prefix}"[1-"${num_computes}"] systemctl restart slurmd
		scontrol update nodename="${compute_prefix}"[1-"${num_computes}"] state=idle
	fi

	set +x
}

enable_repo() {
	local VERSION_MAJOR_MINOR RELEASE_REPO STAGING_REPO RELEASE_RPM
	local VERSION_MAJOR_MINOR
	# is this an update (micro) release?
	VERSION_MINOR=$(echo "${Version}" | awk -F. '{print $2}')
	VERSION_MICRO=$(echo "${Version}" | awk -F. '{print $3}')
	VERSION_MAJOR_MINOR=$(echo "${Version}" | awk -F. '{print $1"."$2}')

	# shellcheck disable=SC2153
	echo "--> VERSION_MAJOR=${VERSION_MAJOR}"
	echo "--> VERSION_MINOR=${VERSION_MINOR}"
	if [ -n "${VERSION_MICRO}" ]; then
		echo "--> VERSION_MICRO=${VERSION_MICRO}"
	fi
	echo "--> VERSION_MAJOR_MINOR=${VERSION_MAJOR_MINOR}"

	RELEASE_REPO="http://repos.openhpc.community/OpenHPC/${VERSION_MAJOR}"
	STAGING_REPO="http://repos.openhpc.community/.staging/OpenHPC/${VERSION_MAJOR}"
	if [[ "${VERSION_MAJOR}" == "2" ]]; then
		OBS_KEY="https://obs.openhpc.community/projects/OpenHPC/public_key"
	else
		OBS_KEY="http://obs.openhpc.community:82/OpenHPC${VERSION_MAJOR}:/${VERSION_MAJOR}.0:/Factory/${os_repo}/repodata/repomd.xml.key"
	fi
	STAGING_REPO_KEY="${STAGING_REPO}/${os_repo}/repodata/repomd.xml.key"
	RELEASE_REPO_KEY="${RELEASE_REPO}/${os_repo}/repodata/repomd.xml.key"

	echo "--> Importing OBS key (${OBS_KEY})"
	rpm --import "${OBS_KEY}"
	echo "--> Importing staging key (${STAGING_REPO_KEY})"
	rpm --import "${STAGING_REPO_KEY}"
	echo "--> Importing release key (${RELEASE_REPO_KEY})"
	rpm --import "${RELEASE_REPO_KEY}"

	if [[ "${Repo}" != "Factory" ]]; then
		# The "Factory" repository is setup via ansible.
		# Remove the "Factory" repository if not testing "Factory"
		rm -vf /etc/yum.repos.d/OpenHPC-obs-factory.repo /etc/zypp/repos.d/OpenHPC-obs-factory.repo
	fi

	if [[ "${VERSION_MINOR}" != "0" ]] || [ -n "${VERSION_MICRO}" ]; then
		# If not testing the initial release we always want to install
		# the release RPM.
		RELEASE_RPM="${RELEASE_REPO}/${os_repo}/${Architecture}/ohpc-release-${VERSION_MAJOR}-1${os_dist}.${Architecture}.rpm"
	fi
	if [[ "${Repo}" == "Release" ]]; then
		RELEASE_RPM="${RELEASE_REPO}/${os_repo}/${Architecture}/ohpc-release-${VERSION_MAJOR}-1${os_dist}.${Architecture}.rpm"
	fi
	if [[ "${Repo}" == "Staging" ]]; then
		# need staging repo if this is first release in the series...
		if [[ "${VERSION_MINOR}" == "0" ]] && [ -z "${VERSION_MICRO}" ]; then
			RELEASE_RPM="${STAGING_REPO}/${os_repo}/${Architecture}/ohpc-release-${VERSION_MAJOR}-1${os_dist}.${Architecture}.rpm"
		else
			RELEASE_RPM="${RELEASE_REPO}/${os_repo}/${Architecture}/ohpc-release-${VERSION_MAJOR}-1${os_dist}.${Architecture}.rpm"
		fi
	fi

	if [ -n "${RELEASE_RPM}" ]; then
		echo "RELEASE_RPM = ${RELEASE_RPM}"

		install_package "${RELEASE_RPM}"
	fi

	# Use .staging area for final release testing (assuming this is not an upgrade test)
	if [ "${Upgrade}" == "false" ]; then
		if [[ "${Repo}" == "Staging" ]]; then
			sed -e 's|community/OpenHPC/|community/.staging/OpenHPC/|' \
				-i "${repo_file}" || ERROR "Unable to use staging repo"
			if [[ "${DISTRIBUTION}" =~ "leap" ]]; then
				"${PKG_MANAGER}" clean -a
			fi
		fi
	fi
}

switch_repo_to_http() {
	if [[ "${os_repo}" == "EL_"* ]]; then
		sed -i '/\/metalink?/ s/$/\&protocol=http/g' "${repo_dir}/"*repo
		sed -i '/\/mirrorlist?/ s/$/\&protocol=http/g' "${repo_dir}/"*repo
	fi
}
