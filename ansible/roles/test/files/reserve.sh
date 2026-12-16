#!/bin/bash

# Reserve this test cluster for one person. The script is installed as
# reserve, extend and release and selects the action by the name it was
# called with. /etc/profile.d/zz-reservation.sh shows the reservation in
# the prompt.

set -o errexit -o nounset -o pipefail

RESERVATION_FILE=${RESERVATION_FILE:-/var/lib/reservation/current}
MAX_HOURS=99

show_usage() {
	echo "Usage"
	echo "  reserve                  Show the current reservation"
	echo "  reserve <name> <hours>   Reserve this system for <name>"
	echo "  extend <hours>           Add <hours> to the current reservation"
	echo "  release                  Release the current reservation"
	echo
	echo "A reservation ends automatically and lasts at most ${MAX_HOURS} hours."
	echo "'reserve' by the name that holds the reservation makes it last at"
	echo "least <hours> from now."
}

parse_hours() {
	if [[ ! $1 =~ ^[0-9]{1,2}$ ]] || ((10#$1 < 1 || 10#$1 > MAX_HOURS)); then
		echo "<hours> has to be a number from 1 to ${MAX_HOURS}" >&2
		exit 1
	fi
	# A leading zero would make bash read the number as octal.
	HOURS=$((10#$1))
}

# Sets NAME and EXPIRY and returns 0 if the system is reserved right now.
load_reservation() {
	NAME=""
	EXPIRY=0
	[ -r "${RESERVATION_FILE}" ] || return 1
	read -r NAME EXPIRY <"${RESERVATION_FILE}" || true
	[[ ${EXPIRY} =~ ^[0-9]+$ ]] && ((EXPIRY > NOW))
}

save_reservation() {
	local tmp
	tmp=$(mktemp "${RESERVATION_FILE}.XXXXXX")
	echo "$1 $2" >"${tmp}"
	chmod 0644 "${tmp}"
	mv "${tmp}" "${RESERVATION_FILE}"
}

remaining() {
	local minutes=$((($1 - NOW + 59) / 60))
	printf '%dh%02dm' $((minutes / 60)) $((minutes % 60))
}

show_reservation() {
	echo "Reserved for ${NAME} for another $(remaining "${EXPIRY}") (until $(date -d "@${EXPIRY}" '+%F %R %Z'))"
}

NOW=$(date +%s)

# Two people can run reserve at the same time.
exec 9>>"${RESERVATION_FILE}.lock"
flock 9

case "${0##*/}" in
reserve | reserve.sh)
	if [ $# -eq 0 ]; then
		if load_reservation; then
			show_reservation
		else
			echo "Not reserved"
		fi
		exit 0
	fi
	if [ $# -ne 2 ] || [[ $1 == -* ]]; then
		show_usage
		exit 1
	fi
	if [[ ! $1 =~ ^[A-Za-z0-9._-]{1,16}$ ]]; then
		echo "<name> can contain up to 16 letters, digits, '.', '_' and '-'" >&2
		exit 1
	fi
	parse_hours "$2"
	NEW_EXPIRY=$((NOW + HOURS * 3600))
	if load_reservation; then
		if [ "${NAME}" != "$1" ]; then
			show_reservation >&2
			echo "Use 'extend <hours>' to extend it or 'release' to end it" >&2
			exit 1
		fi
		# A script that runs "reserve <name> <hours>" again after a failure
		# must get the same result and must not shorten the reservation.
		if ((EXPIRY > NEW_EXPIRY)); then
			NEW_EXPIRY=${EXPIRY}
		fi
	fi
	NAME=$1
	EXPIRY=${NEW_EXPIRY}
	save_reservation "${NAME}" "${EXPIRY}"
	show_reservation
	;;
extend)
	if [ $# -ne 1 ] || [[ $1 == -* ]]; then
		show_usage
		exit 1
	fi
	parse_hours "$1"
	if ! load_reservation; then
		echo "Not reserved, use 'reserve <name> <hours>'" >&2
		exit 1
	fi
	EXPIRY=$((EXPIRY + HOURS * 3600))
	if ((EXPIRY > NOW + MAX_HOURS * 3600)); then
		EXPIRY=$((NOW + MAX_HOURS * 3600))
		echo "Limited to ${MAX_HOURS} hours from now"
	fi
	save_reservation "${NAME}" "${EXPIRY}"
	show_reservation
	;;
release)
	if [ $# -ne 0 ]; then
		show_usage
		exit 1
	fi
	if load_reservation; then
		echo "Released the reservation of ${NAME}"
	else
		echo "Not reserved"
	fi
	rm -f "${RESERVATION_FILE}"
	;;
*)
	show_usage
	exit 1
	;;
esac
