#!/bin/bash
export ip="$1"
export port="$2"
export ip4p="$3"
export inner_port="$4"
export protocol="$5"
export inner_ip="$6"
shift 6

. /usr/share/libubox/jshn.sh
INITD='/etc/init.d/natmap'
STATUS_PATH='/var/run/natmap'

# fallloop <tag> <func> [args...]
# Retry with progressive backoff (5s -> 15s -> 60s -> 300s) and cancel stale retries for the same tag.
fallloop() {
	local tag="$1"; shift
	local func="$1"; shift
	local pidfile="$STATUS_PATH/.retry_${tag}.pid"
	local old_pid

	mkdir -p "$STATUS_PATH" 2>/dev/null
	if [ -f "$pidfile" ]; then
		old_pid="$(cat "$pidfile" 2>/dev/null)"
		[ -n "$old_pid" ] && kill "$old_pid" 2>/dev/null
		rm -f "$pidfile"
	fi

	(
		local my_pid="${BASHPID:-$$}"
		local delay
		echo "$my_pid" > "$pidfile"
		trap '[ "$(cat "$pidfile" 2>/dev/null)" = "$my_pid" ] && rm -f "$pidfile"; exit 0' TERM INT

		for delay in 5 15 60 300 ""; do
			[ "$(cat "$pidfile" 2>/dev/null)" = "$my_pid" ] || exit 0
			$func "$@" && break
			[ -z "$delay" ] && break
			sleep "$delay" &
			wait $! 2>/dev/null
		done

		[ "$(cat "$pidfile" 2>/dev/null)" = "$my_pid" ] && rm -f "$pidfile"
	) &
}

# Respawn sibling UDP instances on the same inner_ip if their mapped public IP lags behind.
check_peer_ip_drift() {
	[ -n "$ip" -a -n "$inner_ip" ] || return 0
	sleep 5

	local f base other_pid other_sid other_comment other_ip other_proto other_inner_ip
	local lock_file now last
	for f in "$STATUS_PATH"/*.json; do
		[ -f "$f" ] || continue
		base="${f##*/}"
		case "$base" in
			[0-9]*.json) ;;
			*) continue ;;
		esac

		other_pid="${base%.json}"
		[ "$other_pid" = "$PPID" ] && continue
		kill -0 "$other_pid" 2>/dev/null || continue

		other_sid="$(jsonfilter -q -i "$f" -e '@.sid')"
		[ -z "$other_sid" -o "$other_sid" = "$SECTIONID" ] && continue
		other_inner_ip="$(jsonfilter -q -i "$f" -e '@.inner_ip')"
		[ "$other_inner_ip" = "$inner_ip" ] || continue
		other_proto="$(jsonfilter -q -i "$f" -e '@.protocol')"
		[ "$other_proto" = "udp" ] || continue
		other_ip="$(jsonfilter -q -i "$f" -e '@.ip')"
		[ -n "$other_ip" -a "$other_ip" != "$ip" ] || continue
		other_comment="$(jsonfilter -q -i "$f" -e '@.comment')"

		lock_file="$STATUS_PATH/.drift_${other_sid}"
		now="$(date +%s)"
		last="$(cat "$lock_file" 2>/dev/null)"
		if [ -n "$last" ] && [ $((now - last)) -lt 60 ]; then
			continue
		fi
		echo "$now" > "$lock_file"

		logger -t natmap "IP drift detected on ${other_sid}${other_comment:+ ($other_comment)}: $other_ip != $ip ($inner_ip), restarting pid $other_pid"
		rm -f "$f"
		kill "$other_pid" 2>/dev/null
	done
}

# keep dest_port(forward port) consistent with public port
if [ -n "$RWFW" -a "$($INITD info|jsonfilter -qe "@['$(basename $INITD)'].instances['$SECTIONID'].data.firewall[0].dest_port")" != "$port" ]; then
	export PUBPORT="$port" #PROCD_DEBUG=1
	$INITD start "$SECTIONID"
fi
(
	json_init
	json_add_string sid "$SECTIONID"
	json_add_string comment "$COMMENT"
	json_add_string ip "$ip"
	json_add_int port "$port"
	json_add_string ip4p "$ip4p"
	json_add_int inner_port "$inner_port"
	json_add_string protocol "$protocol"
	json_add_string inner_ip "$inner_ip"
	json_dump > "$STATUS_PATH/$PPID.json"
)
check_peer_ip_drift &

if [ -n "$REFRESH" ]; then
	json_init
	json_load "$REFRESH_PARAM"
	json_add_int port "$port"
	$REFRESH "$(json_dump)"
fi
if [ -n "$NOTIFY" ]; then
	_text="$(jsonfilter -qs "$NOTIFY_PARAM" -e '@["text"]')"
	[ -z "$_text" ] && _text="NATMap: ${COMMENT:+$COMMENT: }[${protocol^^}] $inner_ip:$inner_port -> $ip:$port" \
	|| _text="$(echo "$_text" | sed " \
		s|<comment>|$COMMENT|g; \
		s|<protocol>|$protocol|g; \
		s|<inner_ip>|$inner_ip|g; \
		s|<inner_port>|$inner_port|g; \
		s|<ip>|$ip|g; \
		s|<port>|$port|g")"
	json_init
	json_load "$NOTIFY_PARAM"
	json_add_string comment "$COMMENT"
	json_add_string text "$_text"
	fallloop "${SECTIONID}_notify" $NOTIFY "$(json_dump)"
fi
if [ -n "$DDNS" ]; then
	_hostype="$(jsonfilter -qs "$DDNS_PARAM" -e '@["hostype"]')"
	_content="$(jsonfilter -qs "$DDNS_PARAM" -e '@["txt_content"]')"
	_svcparams="$(jsonfilter -qs "$DDNS_PARAM" -e '@["https_svcparams"]')"
	_content="$(echo "$_content" | sed "s,{{port}},${port},")"                                          # port
	_svcparams="$(echo "$_svcparams" | sed -E "s,\s*(port=\d*|$), port=${port},")"                      # port
	_content="$(echo "$_content" | sed "s,{{ip}},${ip},")"                                              # ip
	[ "$_hostype" = A ]    && _svcparams="$(echo "$_svcparams" | sed -E "s|\b(ipv4hint=)\S*|\1${ip}|")" # ipv4hint
	[ "$_hostype" = AAAA ] && _svcparams="$(echo "$_svcparams" | sed -E "s|\b(ipv6hint=)\S*|\1${ip}|")" # ipv6hint
	json_init
	json_load "$DDNS_PARAM"
	json_add_string txt_content "$_content"
	json_add_string https_svcparams "$_svcparams"
	json_add_string ip "$ip"
	json_add_string ip4p "$ip4p"
	json_add_int port "$port"
	fallloop "${SECTIONID}_ddns" $DDNS "$(json_dump)"
fi

[ -n "${CUSTOM_SCRIPT}" ] && {
	export -n CUSTOM_SCRIPT
	exec "${CUSTOM_SCRIPT}" "$ip" "$port" "$ip4p" "$inner_port" "$protocol" "$inner_ip" "$SECTIONID" "$COMMENT" "$@"
}
