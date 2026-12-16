# shellcheck shell=bash
# Show in the prompt if this system is reserved (see reserve, extend and
# release in /usr/local/bin).

# The prompt function uses bash features and only makes sense in an
# interactive shell.
if [ -z "${BASH_VERSION:-}" ] || [[ $- != *i* ]]; then
	return
fi

RESERVATION_FILE=${RESERVATION_FILE:-/var/lib/reservation/current}
RESERVATION_PS1=""

function reservation_prompt {
	local name="" expiry="" now minutes
	# /etc/bashrc sets PS1 after this file has been read. Changing PS1
	# before every prompt works independently of that order.
	PS1=${PS1#"${RESERVATION_PS1}"}
	printf -v now '%(%s)T' -1
	if [ -r "${RESERVATION_FILE}" ]; then
		read -r name expiry <"${RESERVATION_FILE}"
	fi
	if [[ ${expiry} =~ ^[0-9]+$ ]] && ((expiry > now)); then
		minutes=$(((expiry - now + 59) / 60))
		printf -v RESERVATION_PS1 '\\[\\e[1;31m\\][reserved: %s %dh%02dm]\\[\\e[0m\\] ' \
			"${name//[^A-Za-z0-9._-]/}" $((minutes / 60)) $((minutes % 60))
	else
		RESERVATION_PS1='\[\e[32m\][free]\[\e[0m\] '
	fi
	PS1="${RESERVATION_PS1}${PS1}"
}

if [ "$PROMPT_COMMAND" == "" ]; then
	PROMPT_COMMAND="reservation_prompt"
else
	PROMPT_COMMAND="$PROMPT_COMMAND; reservation_prompt"
fi
