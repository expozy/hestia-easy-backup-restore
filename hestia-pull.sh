#!/usr/bin/env bash
#===============================================================================
#  hestia-pull.sh - downloads the Hestia archives of one server (Server A, the old one) and
#  restores them on this one (Server B, the new one)
#
#  Run it as root on the server where the restore should happen (Server B).
#  In the messages the two servers are called "Server A" and "Server B"; --src-name
#  and --dst-name (or SRC_LABEL / DST_LABEL) give them their real names.
#  Works with menus (arrows + Enter):
#      1) connection screen - host, port, user, BPATH (edited in place)
#      2) SSH asks for the password - once; it is not saved anywhere
#      3) main menu: chosen accounts / ALL accounts / align the server /
#         check the sites / report on DNS, Cloudflare and SSL / change the address
#         in Cloudflare / refresh / connection
#      4) for each account: downloads the archive to /backup, checks that the PHP versions
#         and templates of its domains exist here (a missing PHP version can be
#         installed with v-add-web-php) and runs v-restore-user
#      5) after the restore: compares with the archive that everything is in place (sites, databases,
#         mail, DNS) and asks each site directly here, without waiting for DNS
#
#  "Align the server" applies the settings of the old server here - PHP versions and
#  extensions, php.ini, Hestia templates and hosting packages, the database
#  settings (including everything given explicitly in my.cnf there), Apache modules,
#  panel settings, firewall rules.
#  The global service configurations (nginx, mail, redis...) are shown for
#  comparison, but are not overwritten automatically.
#  All of this is collected on the old server with hestia-export.sh, which uploads
#  hestia-server-profile.tar.gz next to the archives. It is best to do the alignment
#  BEFORE restoring the accounts. There is also a report without changes (what WOULD
#  change) and a way to undo what was already applied.
#
#  Domains behind Cloudflare: their A record points to Cloudflare, so the report
#  finds out where the traffic goes with a test request (one request to a non-existent
#  address of the site), which it then looks for in the log here. If the traffic still goes to the
#  old server, the request stays as one line in its log.
#  Self-signed certificates of the sites do not get in the way of the checks.
#
#  Changing the address in Cloudflare (the last step): with an API token it finds in
#  all zones the A records that point to the old server, and the TXT records (SPF)
#  that mention its address; it shows them and after a confirmation replaces it with
#  the address of this server. Only records of domains that exist here are
#  marked; without an explicit "yes" to the last question nothing changes. The change can
#  be undone from the same menu. With the same token the DNS report reads the records themselves
#  and the SSL mode in Cloudflare - exactly and without test requests to the sites.
#  The token is typed hidden, when it is needed. It can also come from the environment
#  variable CF_API_TOKEN or from a file (--cf-token-file). It is not saved anywhere
#  and is not passed on the command line, where other users could see it.
#
#  In the archive storage the script only reads - it deletes and changes nothing.
#
#  Usage:
#      ./hestia-pull.sh                  the menus, with the settings below
#      ./hestia-pull.sh -a ivan,petar    these accounts directly, without the main menu
#      ./hestia-pull.sh --all            all accounts directly
#      ./hestia-pull.sh -H 1.2.3.4 -p 22 -u backup -b backups/hestia
#
#  Options (each replaces the matching setting below):
#      -H, --host HOST        address of the server with the archives
#      -p, --port PORT        SSH port
#      -u, --user NAME        SSH/SFTP user
#      -b, --bpath PATH       folder with the archives (relative to the user's home
#                             or an absolute path)
#      -i, --key FILE         SSH key instead of a password (optional)
#      -a, --account LIST     accounts, separated by commas
#      -A, --all              all accounts
#          --src-name NAME    what to call the old server (default "Server A")
#          --dst-name NAME    what to call this server (default "Server B")
#          --cf-token-file F  file with the Cloudflare API token (first line; chmod 600)
#          --cf-old-ip ADDR   the address of the old server in Cloudflare (otherwise you choose)
#          --cf-new-ip ADDR   the address of this server (otherwise taken from Hestia)
#          --plain            simple numbered menus instead of arrows
#      -h, --help             this help
#===============================================================================

set -uo pipefail

#------------------------------ Settings ---------------------------------------
# Where the archives of the old server (Server A) are downloaded from. Change it here, on the
# connection screen, with the options above or with environment variables
# (e.g. SRC_PORT=22 ./hestia-pull.sh). Do NOT put a password here.
SRC_HOST="${SRC_HOST:-}"
SRC_PORT="${SRC_PORT:-22}"
SRC_USER="${SRC_USER:-}"
SRC_BPATH="${SRC_BPATH:-}"
SRC_KEY="${SRC_KEY:-}"

SRC_LABEL="${SRC_LABEL:-Server A}"      # what the old server is called in the messages (--src-name)
DST_LABEL="${DST_LABEL:-Server B}"      # what this server is called (--dst-name)
WITH_SRC="with"
LOG_DIR="${LOG_DIR:-/var/log/hestia-pull}"
PROFILE_NAME="${PROFILE_NAME:-hestia-server-profile.tar.gz}"   # made by hestia-export.sh
#-------------------------------------------------------------------------------

DNS_RESOLVER="${DNS_RESOLVER:-1.1.1.1}"          # public DNS server for the DNS report
DNS_CHECK_NAME="${DNS_CHECK_NAME:-example.com}"  # this name is used to check that it answers
STATE_DIR="${STATE_DIR:-/var/lib/hestia-pull}"   # the journal of changes made by "Align" is here
JOURNAL="$STATE_DIR/changes.log"
REPORT_DIR="${REPORT_DIR:-/root}"                # reports are saved here
RESTART_WAIT="${RESTART_WAIT:-150}"               # how many seconds to wait for a delayed web server restart
# Cloudflare: replacing the address of the old server with this one in the DNS records.
# The token is asked for when needed; it can also come from the environment variable CF_API_TOKEN
# or from a file (CF_TOKEN_FILE / --cf-token-file). Do NOT put a token in this script.
CF_TOKEN_FILE="${CF_TOKEN_FILE:-}"               # a file whose first line is the token (chmod 600)
CF_OLD_IP="${CF_OLD_IP:-}"                       # address of the old server; empty = chosen from a list
CF_NEW_IP="${CF_NEW_IP:-}"                       # address of this server; empty = taken from Hestia
CF_API="${CF_API:-https://api.cloudflare.com/client/v4}"
CHECK_HTTP_PORT="${CHECK_HTTP_PORT:-80}"
CHECK_HTTPS_PORT="${CHECK_HTTPS_PORT:-443}"

PHP_ETC="${PHP_ETC:-/etc/php}"
APACHE_ETC="${APACHE_ETC:-/etc/apache2}"
SYS_ROOT="${SYS_ROOT:-}"              # for tests: a prefix before /etc
MYSQL_MAIN_CNF="${MYSQL_MAIN_CNF:-/etc/mysql/my.cnf}"
MYSQL_DROPIN=""

ACCOUNTS_ARG=""
ALL_ARG="no"
PLAIN="no"
LOG=""
CTL=""
CTL_DIR=""
TARGET=""
SFTP_TARGET=""
MASTER_ID=""          # "user@host:port" of the open connection
CONN_ERR=""
SETTINGS_ERR=""
DEL_LOCAL="no"
STEP_MODE="no"
PHP_POLICY="ask"      # when a PHP version is missing: ask | auto | skip
ANY_FAILED=0
L_HESTIA=""
L_BACKUP=""
L_WEBTPL=""           # the folder with the Hestia templates here
L_WEB_SYSTEM=""
L_WEB_BACKEND=""
L_PROXY_SYSTEM=""
L_DNS_SYSTEM=""
L_MAIL_SYSTEM=""
OS_HERE=""
PROBE_CF="no"
PROBE_HERE="no"
PROBE_CODE=""
PROBE_TO=""
RESTART_STUCK="no"    # Hestia's delayed restart did not happen in time -> no more waiting
JOURNAL_WARNED="no"
TMPD=""               # temporary folder for this run (deleted on exit)
CF_TOKEN=""           # the Cloudflare API token - only in memory, while the script runs
# the token from the environment is taken at once and removed from there, so that the other
# programs the script starts (ssh, the Hestia commands) do not inherit it
CF_TOKEN_ENV="${CF_API_TOKEN:-${CLOUDFLARE_API_TOKEN:-}}"
unset CF_API_TOKEN CLOUDFLARE_API_TOKEN
CF_READY="no"         # yes = the zones were read with this token
CF_KIND=""
CF_ASK="no"           # yes = the token from the variable/file was refused -> it is asked for by hand
CF_ERR=""
CF_HTTP=""
CF_OLD=""
CF_NEW=""
declare -a CF_ZONE_ID=() CF_ZONE_NAME=() CF_R_ZONE=() CF_R_ID=() CF_R_TYPE=() CF_R_NAME=() CF_R_C64=() CF_R_PROX=()
declare -A CF_LOCAL=() CF_LMAIL=() CF_ZID=() CF_ZSTATUS=() CF_ZSSL=() HERE_IP=() PUBOF=()
W_WHERE="" W_KIND="" W_CF="" W_A="" W_STRICT="" W_MODE=""
MX_HOST="" MX_A=""
VERIFY_LINE=""
SITE_BAD=0
FAIL_REASON=""
DONE_NOTE=""

declare -a SSH_OPTS=() SFTP_OPTS=()
declare -a ARC_USER=() ARC_KEY=() ARC_SIZE=() ARC_FILE=()   # all archives, newest first
declare -a ACC_NAME=()                                      # the accounts, in alphabetical order
declare -A A_COUNT=() A_FIRST=() CHOSEN=()                  # number of archives, newest archive, chosen archive
declare -a SELECTED=() PARSED=() NAME_LINES=()
declare -a RES_NAME=() RES_STATUS=() RES_NOTE=()
declare -a REQ_NOTES=()                                     # notes from the PHP/template check
declare -a RESTORED=() LOCAL_SEL=() SITE_ROWS=() VERIFY_NOTES=() POST_NOTES=()

# aligning with the old server
PDIR=""                                                     # the unpacked profile
HAS_PROFILE="no"                                            # is there a profile next to the archives
D_DEF=""
D_DEF_LOC=""
D_TZ=""
D_TZ_LOC=""
declare -a D_AMOD=() D_AMOD_NA=() D_HCONF=() D_FW=() D_FW_SKIP=() D_FW_IPSET=() D_GF=() GNOTES=()
# keys from hestia.conf that may be carried over (the same list is in hestia-export.sh)
HCONF_KEYS='^(BACKUP_GZIP|BACKUP_MODE|DB_PMA_ALIAS|DB_PGA_ALIAS|WEBMAIL_ALIAS|ENFORCE_SUBDOMAIN_OWNERSHIP|DOMAINDIR_WRITABLE|INACTIVE_SESSION_TIMEOUT|LOGIN_STYLE|LANGUAGE|THEME|UPGRADE_SEND_EMAIL|UPGRADE_SEND_EMAIL_LOG|APP_NAME|TITLE|FROM_EMAIL|FROM_NAME|SUBJECT_EMAIL|HIDE_DOCS|POLICY_[A-Z_]+)='
declare -A PM=() RV=() LV=()                                # metadata; database variables there and here
declare -a D_VERS=() D_PKGS=() D_EXTRA=() D_SKIP=() D_INI=() D_TPL=() D_HPKG=()
declare -a D_MYC=() D_MYS=() D_MYX=() D_MYX_SKIP=() D_MYNOTE=() D_OPKG=() GAPS=() REPORT=() SEC_IDS=()
# database settings that decide whether the applications behave the same
MY_COMPAT=(sql_mode max_allowed_packet character_set_server collation_server
	innodb_strict_mode innodb_file_per_table innodb_default_row_format default_storage_engine
	group_concat_max_len explicit_defaults_for_timestamp event_scheduler
	log_bin_trust_function_creators local_infile ft_min_word_len innodb_ft_min_token_size
	max_connections max_connect_errors wait_timeout interactive_timeout
	innodb_lock_wait_timeout net_read_timeout net_write_timeout)
# performance settings - they depend on the memory of the particular server
MY_SIZING=(innodb_buffer_pool_size innodb_log_buffer_size innodb_flush_log_at_trx_commit
	innodb_io_capacity tmp_table_size max_heap_table_size key_buffer_size table_open_cache
	table_definition_cache thread_cache_size join_buffer_size sort_buffer_size
	read_buffer_size read_rnd_buffer_size query_cache_type query_cache_size query_cache_limit)

# database settings that describe the server itself (paths, ports, replication,
# identity) or cannot be changed on a running database - these are never carried over
MY_NEVER='^(datadir|basedir|tmpdir|socket|pid_file|port|extra_port|bind_address|user|hostname|server_id|report_.*|log_error|log_bin.*|relay_log.*|binlog_.*|sync_binlog|expire_logs_days|.*_file|.*_dir|.*_path|ssl_.*|tls_.*|wsrep_.*|gtid_.*|innodb_page_size|innodb_log_file_size|innodb_log_files_in_group|innodb_undo.*|innodb_data_.*|lower_case_table_names|skip_grant_tables|skip_networking|init_connect|init_slave|plugin_load.*|read_only|super_read_only|.*(password|passwd|secret).*)$'

# state of the menus
UI_ON="no"
UI_TITLE=""
UI_COLHEAD=""
UI_MSG=""
UI_KEY=""
UI_QLABEL="back"      # what q does in the current menu
UI_CUR=0
UI_TOP=0
UI_ROWS=24
UI_COLS=80
declare -a UI_HEAD=() UI_ITEMS=() UI_MARK=()
declare -a UI_PRESET=()   # initial marks for the next menu with check marks (optional)

RE_USER='^[A-Za-z0-9]([A-Za-z0-9._-]{0,62}[A-Za-z0-9])?$'
RE_HOST='^[A-Za-z0-9:][A-Za-z0-9._:-]*$'
RE_BPATH='^[A-Za-z0-9._/+@-]+$'
RE_NAME='^[A-Za-z0-9][A-Za-z0-9._-]*$'
# name of a Hestia archive: account.YYYY-MM-DD[_HH-MM-SS].tar
RE_ARCHIVE='^([A-Za-z0-9]([A-Za-z0-9._-]{0,62}[A-Za-z0-9])?)\.([0-9]{4}-[0-9]{2}-[0-9]{2}(_[0-9]{2}-[0-9]{2}-[0-9]{2})?)\.tar$'

if [ -t 1 ]; then
	C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[1m' C_D=$'\e[2m' C_0=$'\e[0m'
else
	C_R="" C_G="" C_Y="" C_B="" C_D="" C_0=""
fi

#------------------------------- Helpers ---------------------------------------
log() {
	[ -n "$LOG" ] && printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> "$LOG" 2> /dev/null
	return 0
}
info() {
	ui_leave
	printf '%s==>%s %s\n' "$C_B" "$C_0" "$*"
	log "$*"
}
step() {
	printf '  %s->%s %s\n' "$C_B" "$C_0" "$*"
	log "  $*"
}
ok() {
	printf '  %s+%s %s\n' "$C_G" "$C_0" "$*"
	log "OK: $*"
}
warn() {
	ui_leave
	printf '%s!  %s%s\n' "$C_Y" "$*" "$C_0" >&2
	log "WARN: $*"
}
err() {
	ui_leave
	printf '%sERROR: %s%s\n' "$C_R" "$*" "$C_0" >&2
	log "ERROR: $*"
}
die() {
	err "$*"
	exit 1
}

usage() { sed -n '2,/^#====/{/^#====/d; s/^# \{0,2\}//; p}' "$0"; }

# ask_yn "question" y|n  -> 0 = yes, 1 = no
ask_yn() {
	local q="$1" def="${2:-n}" ans hint="[y/N]"
	[ "$def" = y ] && hint="[Y/n]"
	ui_leave
	while true; do
		read -r -p "$q $hint " ans || exit 1
		case "${ans:-$def}" in
			y | Y | yes | YES) return 0 ;;
			n | N | no | NO) return 1 ;;
		esac
	done
}

# bytes -> readable size
human() {
	LC_ALL=C awk -v b="${1:-0}" 'BEGIN {
		split("B KB MB GB TB", u, " "); i = 1
		while (b >= 1024 && i < 5) { b /= 1024; i++ }
		if (i == 1) printf "%d %s", b, u[i]; else printf "%.1f %s", b, u[i]
	}'
}

# free bytes in the file system of a given folder
free_bytes() { df -Pk "$1" 2> /dev/null | awk 'NR==2 {printf "%.0f", $4 * 1024}'; }

# "2026-12-25_05-10-02" -> "2026-12-25 05:10"
fmt_key() {
	local d="${1%%_*}" t=""
	[[ "$1" == *_* ]] && t="${1#*_}"
	if [ -n "$t" ]; then printf '%s %s:%s' "$d" "${t:0:2}" "${t:3:2}"; else printf '%s' "$d"; fi
}

# value of KEY='...' from a Hestia configuration file
conf_get() { sed -n "s/^$2='\(.*\)'.*/\1/p" "$1" 2> /dev/null | head -n1; }

# value of KEY='...' from a line of web.conf:  kv BACKEND "$line"
kv() {
	local re="(^|[[:space:]])$1='([^']*)'"
	if [[ "$2" =~ $re ]]; then printf '%s' "${BASH_REMATCH[2]}"; fi
	return 0
}

# PHP versions that have a backend template on this server: "8.2 8.3"
installed_php() {
	local f v out=""
	for f in "$L_WEBTPL/$L_WEB_BACKEND"/PHP-*.tpl; do
		[ -e "$f" ] || continue
		v="${f##*/PHP-}"
		v="${v%.tpl}"
		out+="${v/_/.} "
	done
	printf '%s' "${out% }"
}

# runs a command, shows its output indented and writes it to the log
run_logged() {
	"$@" 2>&1 | tee -a "${LOG:-/dev/null}" | sed -u 's/^/      /'
	return "${PIPESTATUS[0]}"
}

# "1,3 5-7" + number of items -> PARSED (indexes from 0, no repeats)
parse_selection() {
	local input="${1//,/ }" n="$2" tok a b i s dup
	PARSED=()
	for tok in $input; do
		if [[ "$tok" =~ ^([0-9]+)$ ]]; then
			a="${BASH_REMATCH[1]}"
			b="$a"
		elif [[ "$tok" =~ ^([0-9]+)-([0-9]+)$ ]]; then
			a="${BASH_REMATCH[1]}"
			b="${BASH_REMATCH[2]}"
		else
			return 1
		fi
		a=$((10#$a))
		b=$((10#$b))
		((a >= 1 && b <= n && a <= b)) || return 1
		for ((i = a; i <= b; i++)); do
			dup=0
			for s in ${PARSED[@]+"${PARSED[@]}"}; do [ "$s" -eq $((i - 1)) ] && dup=1; done
			[ "$dup" -eq 0 ] && PARSED+=("$((i - 1))")
		done
	done
	[ "${#PARSED[@]}" -gt 0 ]
}

# names -> up to 3 lines of ~70 characters in NAME_LINES
wrap_names() {
	local name line="" shown=0 total=$#
	NAME_LINES=()
	for name in "$@"; do
		if [ -n "$line" ] && [ $((${#line} + ${#name} + 2)) -gt 70 ]; then
			if [ "${#NAME_LINES[@]}" -ge 2 ]; then
				NAME_LINES+=("$line ... and $((total - shown)) more")
				return 0
			fi
			NAME_LINES+=("$line")
			line=""
		fi
		line+="${line:+, }$name"
		shown=$((shown + 1))
	done
	[ -n "$line" ] && NAME_LINES+=("$line")
	return 0
}

#------------------------------- Menus -----------------------------------------
# The menus are drawn on a separate screen (alternate screen); the work - download,
# restore, result - is shown on the normal one, so that it stays in the history.
ui_enter() {
	[ "$UI_ON" = yes ] && return 0
	printf '\e[?1049h\e[?25l'
	UI_ON="yes"
}
ui_leave() {
	[ "$UI_ON" = yes ] || return 0
	printf '\e[?25h\e[?1049l'
	UI_ON="no"
}

ui_size() {
	local s
	s=$(stty size 2> /dev/null) || s=""
	UI_ROWS="${s%% *}"
	UI_COLS="${s##* }"
	[[ "$UI_ROWS" =~ ^[0-9]+$ ]] && [ "$UI_ROWS" -ge 10 ] || UI_ROWS=24
	[[ "$UI_COLS" =~ ^[0-9]+$ ]] && [ "$UI_COLS" -ge 40 ] || UI_COLS=80
}

# reads one key -> UI_KEY: up down pgup pgdn home end space enter eof or the character itself
ui_key() {
	local k="" r="" seq=""
	UI_KEY="none"
	IFS= read -rsn1 k || {
		UI_KEY="eof"
		return 0
	}
	case "$k" in
		'') UI_KEY="enter" ;;
		' ') UI_KEY="space" ;;
		$'\e')
			IFS= read -rsn1 -t 0.3 r || r=""
			if [ "$r" = "[" ] || [ "$r" = "O" ]; then
				# reads the whole sequence - up to the final letter or "~" - so that
				# no characters of it are left (e.g. with Shift+arrow) for the next read
				while IFS= read -rsn1 -t 0.3 k; do
					seq+="$k"
					case "$k" in [A-Za-z~]) break ;; esac
					[ "${#seq}" -ge 8 ] && break
				done
				case "$seq" in
					*A) UI_KEY="up" ;;
					*B) UI_KEY="down" ;;
					*H | 1~ | 7~) UI_KEY="home" ;;
					*F | 4~ | 8~) UI_KEY="end" ;;
					5~ | "5;"*) UI_KEY="pgup" ;;
					6~ | "6;"*) UI_KEY="pgdn" ;;
				esac
			fi
			;;
		*) UI_KEY="$k" ;;
	esac
	return 0
}

ui_draw() {
	local mode="$1" n="${#UI_ITEMS[@]}" i w vis end line pre marked=0 pad="   " out status="" hint
	ui_size
	w=$((UI_COLS - 1))
	[ "$mode" = multi ] && pad="       "

	vis=$((UI_ROWS - ${#UI_HEAD[@]} - 7))
	[ -n "$UI_COLHEAD" ] && vis=$((vis - 1))
	[ "$vis" -lt 3 ] && vis=3
	[ "$vis" -gt "$n" ] && vis="$n"
	[ "$UI_CUR" -lt "$UI_TOP" ] && UI_TOP="$UI_CUR"
	[ "$UI_CUR" -ge "$((UI_TOP + vis))" ] && UI_TOP=$((UI_CUR - vis + 1))
	[ "$UI_TOP" -gt "$((n - vis))" ] && UI_TOP=$((n - vis))
	end=$((UI_TOP + vis))

	line=" $UI_TITLE"
	out=$'\e[H'"${C_B}${line:0:w}${C_0}"$'\e[K\n'
	for line in ${UI_HEAD[@]+"${UI_HEAD[@]}"}; do
		line=" $line"
		out+="${line:0:w}"$'\e[K\n'
	done
	out+=$'\e[K\n'
	if [ -n "$UI_COLHEAD" ]; then
		line="$pad$UI_COLHEAD"
		out+="${C_D}${line:0:w}${C_0}"$'\e[K\n'
	fi
	for ((i = UI_TOP; i < end; i++)); do
		pre="   "
		[ "$i" -eq "$UI_CUR" ] && pre=" > "
		if [ "$mode" = multi ]; then
			if [ "${UI_MARK[i]}" = 1 ]; then pre+="[x] "; else pre+="[ ] "; fi
		fi
		line="$pre${UI_ITEMS[i]} "
		if [ "$i" -eq "$UI_CUR" ]; then
			out+=$'\e[7m'"${line:0:w}"$'\e[0m\e[K\n'
		else
			out+="${line:0:w}"$'\e[K\n'
		fi
	done
	out+=$'\e[K\n'

	if [ "$mode" = multi ]; then
		for i in "${!UI_MARK[@]}"; do [ "${UI_MARK[i]}" = 1 ] && marked=$((marked + 1)); done
		status="marked: $marked of $n"
	fi
	[ "$n" -gt "$vis" ] && status+="${status:+    }rows $((UI_TOP + 1))-$end of $n"
	line=" $status"
	out+="${C_D}${line:0:w}${C_0}"$'\e[K\n'
	line=" ${UI_MSG//[[:cntrl:]]/ }"
	out+="${C_Y}${line:0:w}${C_0}"$'\e[K\n'
	if [ "$mode" = multi ]; then
		hint="Up/Down move   Space marks   a all   n none   Enter continue   q $UI_QLABEL"
	elif [ "$n" -le 9 ]; then
		hint="Up/Down choose   Enter confirms   1-$n directly   q $UI_QLABEL"
	else
		hint="Up/Down choose   Enter confirms   q $UI_QLABEL"
	fi
	line=" $hint"
	out+="${C_D}${line:0:w}${C_0}"$'\e[K\e[J'
	printf '%s' "$out"
}

# the same menus as a numbered list - for --plain or a "dumb" terminal
ui_list_plain() {
	local mode="$1" n="${#UI_ITEMS[@]}" i ans line pre="" preset="no"
	if [ "$mode" = multi ]; then
		for i in "${!UI_MARK[@]}"; do [ "${UI_MARK[i]}" = 1 ] && preset="yes"; done
	fi
	echo
	printf '%s%s%s\n' "$C_B" "$UI_TITLE" "$C_0"
	for line in ${UI_HEAD[@]+"${UI_HEAD[@]}"}; do printf '%s\n' "$line"; done
	[ -n "$UI_MSG" ] && printf '%s%s%s\n' "$C_Y" "$UI_MSG" "$C_0"
	UI_MSG=""
	echo
	[ -n "$UI_COLHEAD" ] && printf '%s     %s%s\n' "$C_D" "$UI_COLHEAD" "$C_0"
	for i in "${!UI_ITEMS[@]}"; do
		if [ "$preset" = yes ]; then
			pre="[ ] "
			[ "${UI_MARK[i]}" = 1 ] && pre="[x] "
		fi
		printf '%3d) %s%s\n' "$((i + 1))" "$pre" "${UI_ITEMS[i]}"
	done
	echo
	while true; do
		if [ "$mode" = multi ]; then
			if [ "$preset" = yes ]; then
				read -r -p "Which? (Enter = the marked ones;  e.g. 1,3  or  1-4;  a = all;  q = $UI_QLABEL): " ans || exit 1
				[ -z "$ans" ] && return 0
			else
				read -r -p "Which? (e.g. 2  or  1,3  or  1-4;  a = all;  q = $UI_QLABEL): " ans || exit 1
			fi
			case "$ans" in
				q | Q) return 1 ;;
				a | A | all)
					for i in "${!UI_ITEMS[@]}"; do UI_MARK[i]=1; done
					return 0
					;;
			esac
			if parse_selection "$ans" "$n"; then
				for i in "${!UI_ITEMS[@]}"; do UI_MARK[i]=0; done
				for i in "${PARSED[@]}"; do UI_MARK[i]=1; done
				return 0
			fi
		else
			read -r -p "Choice [$((UI_CUR + 1))] (q = $UI_QLABEL): " ans || exit 1
			case "$ans" in
				q | Q) return 1 ;;
				"") return 0 ;;
			esac
			if [[ "$ans" =~ ^[0-9]+$ ]] && [ "$((10#$ans))" -ge 1 ] && [ "$((10#$ans))" -le "$n" ]; then
				UI_CUR=$((10#$ans - 1))
				return 0
			fi
		fi
		echo "  Invalid choice."
	done
}

# ui_list single|multi
#   in:   UI_TITLE, UI_HEAD[], UI_COLHEAD, UI_ITEMS[], UI_CUR (starting position)
#   out:  UI_CUR (the chosen row), with multi also UI_MARK[] (1 = marked)
#   returns 0 on Enter, 1 on q (back)
ui_list() {
	local mode="$1" n="${#UI_ITEMS[@]}" i
	[ "$n" -gt 0 ] || return 1
	if [ "$UI_CUR" -lt 0 ] || [ "$UI_CUR" -ge "$n" ]; then UI_CUR=0; fi
	if [ "$mode" = multi ]; then
		UI_MARK=()
		for ((i = 0; i < n; i++)); do
			if [ "${#UI_PRESET[@]}" -eq "$n" ] && [ "${UI_PRESET[i]}" = 1 ]; then UI_MARK+=(1); else UI_MARK+=(0); fi
		done
		UI_PRESET=()
	fi
	if [ "$PLAIN" = yes ]; then
		ui_list_plain "$mode"
		return
	fi

	UI_TOP=0
	ui_enter
	while true; do
		ui_draw "$mode"
		ui_key
		UI_MSG=""
		case "$UI_KEY" in
			up | k) UI_CUR=$(((UI_CUR - 1 + n) % n)) ;;
			down | j) UI_CUR=$(((UI_CUR + 1) % n)) ;;
			pgup)
				UI_CUR=$((UI_CUR - 10))
				[ "$UI_CUR" -lt 0 ] && UI_CUR=0
				;;
			pgdn)
				UI_CUR=$((UI_CUR + 10))
				[ "$UI_CUR" -ge "$n" ] && UI_CUR=$((n - 1))
				;;
			home) UI_CUR=0 ;;
			end) UI_CUR=$((n - 1)) ;;
			enter) return 0 ;;
			q | Q) return 1 ;;
			eof) exit 1 ;;
			space)
				if [ "$mode" = multi ]; then
					UI_MARK[UI_CUR]=$((1 - UI_MARK[UI_CUR]))
					[ "$UI_CUR" -lt "$((n - 1))" ] && UI_CUR=$((UI_CUR + 1))
				fi
				;;
			a | A)
				if [ "$mode" = multi ]; then for ((i = 0; i < n; i++)); do UI_MARK[i]=1; done; fi
				;;
			n | N)
				if [ "$mode" = multi ]; then for ((i = 0; i < n; i++)); do UI_MARK[i]=0; done; fi
				;;
			[1-9])
				if [ "$mode" = single ] && [ "$n" -le 9 ] && [ "$UI_KEY" -le "$n" ]; then
					UI_CUR=$((UI_KEY - 1))
					return 0
				fi
				;;
		esac
	done
}

# edits a value in place: edit_value "Label" VARIABLE_NAME
edit_value() {
	local label="$1" var="$2" new=""
	[ "$UI_ON" = yes ] && printf '\e[?25h'
	printf '\n\n'
	IFS= read -e -r -p "  $label: " -i "${!var}" new || exit 1
	[ "$UI_ON" = yes ] && printf '\e[?25l'
	new="${new#"${new%%[![:space:]]*}"}"
	new="${new%"${new##*[![:space:]]}"}"
	printf -v "$var" '%s' "$new"
}

#------------------------------- Connection ------------------------------------
close_ssh() {
	if [ -n "$CTL" ] && [ -S "$CTL" ]; then
		ssh -o "ControlPath=$CTL" -O exit "$TARGET" > /dev/null 2>&1
	fi
	[ -n "$CTL_DIR" ] && rm -rf "$CTL_DIR"
	CTL=""
	CTL_DIR=""
	MASTER_ID=""
	return 0
}

# shellcheck disable=SC2329  # called from a trap
cleanup() {
	ui_leave
	[ -n "$PDIR" ] && rm -rf "$PDIR"
	[ -n "$TMPD" ] && rm -rf "$TMPD"
	close_ssh
}
# temporary folder for this run; returns 1 if it cannot be created
tmp_dir() {
	if [ -z "$TMPD" ] || [ ! -d "$TMPD" ]; then TMPD=$(mktemp -d /tmp/hpull-tmp.XXXXXX) || return 1; fi
	return 0
}
# shellcheck disable=SC2329  # called from a trap
on_signal() {
	echo
	err "Interrupted."
	exit 130
}
trap cleanup EXIT
trap on_signal INT TERM HUP

# Checks the settings; on a problem fills SETTINGS_ERR and returns 1.
check_settings() {
	SETTINGS_ERR=""
	# the form user@host is allowed too
	if [[ "$SRC_HOST" == *@* ]]; then
		SRC_USER="${SRC_HOST%%@*}"
		SRC_HOST="${SRC_HOST#*@}"
	fi
	# BPATH: without "~/" and "./" at the front and without "/" at the end
	SRC_BPATH="${SRC_BPATH#\~/}"
	SRC_BPATH="${SRC_BPATH#./}"
	while [[ "$SRC_BPATH" == */ && "$SRC_BPATH" != "/" ]]; do SRC_BPATH="${SRC_BPATH%/}"; done

	if ! [[ "$SRC_HOST" =~ $RE_HOST ]]; then
		SETTINGS_ERR="Invalid host: '$SRC_HOST'"
	elif ! [[ "$SRC_PORT" =~ ^[0-9]{1,5}$ ]] || [ "$SRC_PORT" -lt 1 ] || [ "$SRC_PORT" -gt 65535 ]; then
		SETTINGS_ERR="Invalid port: '$SRC_PORT'"
	elif ! [[ "$SRC_USER" =~ $RE_USER ]]; then
		SETTINGS_ERR="Invalid user: '$SRC_USER'"
	elif ! [[ "$SRC_BPATH" =~ $RE_BPATH ]]; then
		SETTINGS_ERR="Invalid BPATH: '$SRC_BPATH' (letters, digits and . _ / + @ -, no spaces)"
	elif [ -n "$SRC_KEY" ] && [ ! -r "$SRC_KEY" ]; then
		SETTINGS_ERR="Cannot read the key: $SRC_KEY"
	fi
	[ -z "$SETTINGS_ERR" ]
}

# Connection screen: shows the values and lets you change them.
screen_connection() {
	UI_CUR=0
	while true; do
		UI_QLABEL="exit"
		UI_TITLE="Connection $WITH_SRC $SRC_LABEL"
		UI_HEAD=(
			"$SRC_LABEL is the old server - its archives are taken from there. $DST_LABEL is this server."
			"The password is not kept anywhere - SSH will ask for it when connecting."
		)
		UI_COLHEAD=""
		UI_ITEMS=(
			"Connect"
			"Host:        $SRC_HOST"
			"Port:        $SRC_PORT"
			"User:        $SRC_USER"
			"BPATH:       $SRC_BPATH"
			"Exit"
		)
		ui_list single || exit 0
		UI_QLABEL="back"
		case "$UI_CUR" in
			0)
				check_settings && return 0
				UI_MSG="$SETTINGS_ERR"
				;;
			1) edit_value "Host" SRC_HOST ;;
			2) edit_value "Port" SRC_PORT ;;
			3) edit_value "User" SRC_USER ;;
			4) edit_value "BPATH" SRC_BPATH ;;
			5) exit 0 ;;
		esac
		if [ "$UI_CUR" -ge 1 ] && [ "$UI_CUR" -le 4 ]; then
			check_settings || UI_MSG="$SETTINGS_ERR"
		fi
	done
}

# Opens ONE SSH connection (the password is typed here). Everything after that - listing
# and downloading - goes through it, without the password being asked for or stored again.
# On failure: returns 1 and fills CONN_ERR.
open_ssh() {
	local id="$SRC_USER@$SRC_HOST:$SRC_PORT"
	CONN_ERR=""

	# the same connection is still open -> it is used (e.g. only BPATH was changed)
	if [ -n "$MASTER_ID" ] && [ "$MASTER_ID" = "$id" ] \
		&& ssh "${SSH_OPTS[@]}" -O check "$TARGET" > /dev/null 2>&1; then
		return 0
	fi
	close_ssh

	CTL_DIR=$(mktemp -d /tmp/hpull.XXXXXX) || {
		CONN_ERR="Cannot create a temporary folder in /tmp."
		return 1
	}
	CTL="$CTL_DIR/s"
	TARGET="$SRC_USER@$SRC_HOST"
	SFTP_TARGET="$TARGET"
	[[ "$SRC_HOST" == *:* ]] && SFTP_TARGET="$SRC_USER@[$SRC_HOST]"     # IPv6

	SSH_OPTS=(-o "ControlPath=$CTL" -o ServerAliveInterval=30 -o ServerAliveCountMax=10 -p "$SRC_PORT")
	SFTP_OPTS=(-o "ControlPath=$CTL" -o ControlMaster=no -o BatchMode=yes -P "$SRC_PORT")

	local first=(-o ControlMaster=yes -o ControlPersist=yes -o ConnectTimeout=20 -o NumberOfPasswordPrompts=3)
	[ -n "$SRC_KEY" ] && first+=(-i "$SRC_KEY")

	info "Opening a connection $WITH_SRC $SRC_LABEL ($TARGET, port $SRC_PORT)"
	echo "    Type the password when SSH asks for it - it is asked only once and is not saved anywhere."
	if ! ssh "${SSH_OPTS[@]}" "${first[@]}" -fN "$TARGET" \
		|| ! ssh "${SSH_OPTS[@]}" -O check "$TARGET" > /dev/null 2>&1; then
		CONN_ERR="Could not connect to $TARGET (port $SRC_PORT) - check the address, the port and the password."
		log "ERROR: $CONN_ERR"
		close_ssh
		return 1
	fi
	MASTER_ID="$id"
	return 0
}

#------------------------------- Archives --------------------------------------
# Reads BPATH over SFTP and fills ARC_* / ACC_NAME / A_COUNT / A_FIRST.
# On failure: returns 1 and fills CONN_ERR.
load_archives() {
	local out rc size name user key file i
	CONN_ERR=""
	ARC_USER=() ARC_KEY=() ARC_SIZE=() ARC_FILE=() ACC_NAME=()
	A_COUNT=() A_FIRST=()

	out=$(printf 'ls -ln %s\n' "$SRC_BPATH" | sftp -q -b - "${SFTP_OPTS[@]}" "$SFTP_TARGET" 2>&1)
	rc=$?
	out="${out//$'\r'/}"
	[ "$rc" -eq 0 ] || {
		CONN_ERR="Cannot read '$SRC_BPATH' on $SRC_LABEL: $(printf '%s\n' "$out" | grep -v '^sftp> ' | tail -n 1)"
		log "ERROR: $CONN_ERR"
		return 1
	}

	while IFS=$'\t' read -r user key size file; do
		[ -n "$user" ] || continue
		i="${#ARC_FILE[@]}"
		ARC_USER+=("$user")
		ARC_KEY+=("$key")
		ARC_SIZE+=("$size")
		ARC_FILE+=("$file")
		if [ -z "${A_COUNT[$user]:-}" ]; then
			ACC_NAME+=("$user")
			A_COUNT[$user]=0
			A_FIRST[$user]="$i"          # the first one met is the newest
		fi
		A_COUNT[$user]=$((A_COUNT[$user] + 1))
	done < <(
		# from the long listing: regular files only -> "size name"
		awk '$1 ~ /^-/ && $5 ~ /^[0-9]+$/ {print $5, $NF}' <<< "$out" \
			| while read -r size name; do
				name="${name##*/}"
				[[ "$name" =~ $RE_ARCHIVE ]] || continue
				printf '%s\t%s\t%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]}" "$size" "$name"
			done | LC_ALL=C sort -t $'\t' -k1,1 -k2,2r
	)

	HAS_PROFILE="no"
	awk -v n="$PROFILE_NAME" '$NF == n || $NF ~ ("/" n "$") {found = 1} END {exit !found}' <<< "$out" && HAS_PROFILE="yes"

	if [ "${#ACC_NAME[@]}" -eq 0 ]; then
		CONN_ERR="There are no Hestia archives in '$SRC_BPATH' on $SRC_LABEL (account.YYYY-MM-DD_HH-MM-SS.tar)."
		log "ERROR: $CONN_ERR"
		return 1
	fi
	log "archives: ${#ARC_FILE[@]} files, ${#ACC_NAME[@]} accounts in $SRC_BPATH"
	return 0
}

# Connection screen -> connecting -> list; repeats until it works (or exit).
connect_flow() {
	while true; do
		screen_connection
		ui_leave
		if open_ssh && load_archives; then return 0; fi
		UI_MSG="$CONN_ERR"
	done
}

#------------------------------- Choice ------------------------------------------
# List with check marks -> SELECTED (indexes into ACC_NAME). Returns 1 on cancel.
pick_accounts() {
	local i u f note
	UI_TITLE="Accounts on $SRC_LABEL - mark the ones to restore"
	UI_HEAD=(
		"\"already here\" = the account exists on $DST_LABEL."
		"Enter with nothing marked takes the account under the cursor."
	)
	UI_COLHEAD=$(printf '%-22s %3s  %-16s %9s' "ACCOUNT" "BKP" "LATEST" "SIZE")
	UI_ITEMS=()
	for i in "${!ACC_NAME[@]}"; do
		u="${ACC_NAME[$i]}"
		f="${A_FIRST[$u]}"
		note=""
		[ -d "$L_HESTIA/data/users/$u" ] && note="  already here"
		UI_ITEMS+=("$(printf '%-22.22s %3s  %-16s %9s%s' "$u" "${A_COUNT[$u]}" \
			"$(fmt_key "${ARC_KEY[$f]}")" "$(human "${ARC_SIZE[$f]}")" "$note")")
	done
	UI_CUR=0
	ui_list multi || return 1

	SELECTED=()
	for i in "${!UI_MARK[@]}"; do [ "${UI_MARK[i]}" = 1 ] && SELECTED+=("$i"); done
	if [ "${#SELECTED[@]}" -eq 0 ]; then
		[ "$PLAIN" = yes ] && return 1
		SELECTED=("$UI_CUR")
	fi
	return 0
}

# Choice of a particular archive (date) for one account -> CHOSEN[account]. Returns 1 on cancel.
pick_archive() {
	local u="$1" i
	local -a idx=()
	UI_TITLE="Archive for $u"
	UI_HEAD=("The newest is at the top.")
	UI_COLHEAD=$(printf '%-16s %9s' "DATE" "SIZE")
	UI_ITEMS=()
	for i in "${!ARC_USER[@]}"; do
		[ "${ARC_USER[$i]}" = "$u" ] || continue
		idx+=("$i")
		UI_ITEMS+=("$(printf '%-16s %9s' "$(fmt_key "${ARC_KEY[$i]}")" "$(human "${ARC_SIZE[$i]}")")")
	done
	UI_CUR=0
	ui_list single || return 1
	CHOSEN[$u]="${idx[$UI_CUR]}"
	return 0
}

#------------------------------- Plan -------------------------------------------
# The questions before the start. Returns 0 = start, 1 = cancel (back to the menu).
plan_restore() {
	local i u x total=0 free multi="no" names="" shown=0
	local -a existing=() keep=()
	DEL_LOCAL="no"
	STEP_MODE="no"
	CHOSEN=()

	# 1) accounts that already exist here
	for i in "${SELECTED[@]}"; do
		[ -d "$L_HESTIA/data/users/${ACC_NAME[$i]}" ] && existing+=("${ACC_NAME[$i]}")
	done
	if [ "${#existing[@]}" -gt 0 ]; then
		wrap_names "${existing[@]}"
		UI_TITLE="${#existing[@]} of the ${#SELECTED[@]} chosen accounts already exist on $DST_LABEL"
		UI_HEAD=("${NAME_LINES[@]}" "" "A restore over an existing account overwrites its files, databases and mail.")
		UI_COLHEAD=""
		UI_CUR=0
		if [ "${#existing[@]}" -eq "${#SELECTED[@]}" ]; then
			UI_ITEMS=("Back - do not touch anything" "Restore over the existing ones")
			ui_list single || return 1
			[ "$UI_CUR" -eq 1 ] || return 1
		else
			UI_ITEMS=(
				"Skip them - restore only the new ones ($((${#SELECTED[@]} - ${#existing[@]})))"
				"Restore over the existing ones too"
				"Back"
			)
			ui_list single || return 1
			case "$UI_CUR" in
				0)
					for i in "${SELECTED[@]}"; do
						[ -d "$L_HESTIA/data/users/${ACC_NAME[$i]}" ] || keep+=("$i")
					done
					SELECTED=("${keep[@]}")
					;;
				1) ;;
				*) return 1 ;;
			esac
		fi
	fi

	# 2) which archive - the newest or by choice
	for i in "${SELECTED[@]}"; do
		u="${ACC_NAME[$i]}"
		CHOSEN[$u]="${A_FIRST[$u]}"
		[ "${A_COUNT[$u]}" -gt 1 ] && multi="yes"
	done
	if [ "$multi" = "yes" ]; then
		UI_TITLE="Which archive should I use?"
		UI_HEAD=()
		UI_COLHEAD=""
		UI_ITEMS=("The newest one for each account" "I will choose a date for each account" "Back")
		UI_CUR=0
		ui_list single || return 1
		case "$UI_CUR" in
			0) ;;
			1)
				for i in "${SELECTED[@]}"; do
					u="${ACC_NAME[$i]}"
					if [ "${A_COUNT[$u]}" -gt 1 ]; then pick_archive "$u" || return 1; fi
				done
				;;
			*) return 1 ;;
		esac
	fi

	# 3) what happens to the downloaded copies here
	for i in "${SELECTED[@]}"; do
		x="${CHOSEN[${ACC_NAME[$i]}]}"
		total=$((total + ARC_SIZE[x]))
	done
	free=$(free_bytes "$L_BACKUP")
	free="${free:-0}"
	UI_TITLE="The downloaded archives after the restore"
	UI_HEAD=(
		"They stay in $L_BACKUP - they take up space and are not visible in the panel."
		"Archives in total: $(human "$total")     free in $L_BACKUP: $(human "$free")"
	)
	UI_COLHEAD=""
	UI_ITEMS=("Keep them in $L_BACKUP" "Delete each one after a successful restore" "Back")
	UI_CUR=0
	if [ "$total" -gt "$free" ]; then
		UI_HEAD+=("Without deleting they will not fit on the disk.")
		UI_CUR=1
	fi
	ui_list single || return 1
	case "$UI_CUR" in
		0) ;;
		1) DEL_LOCAL="yes" ;;
		*) return 1 ;;
	esac

	# 4) without stopping or with a question before each one
	if [ "${#SELECTED[@]}" -gt 1 ]; then
		UI_TITLE="How should I go through the ${#SELECTED[@]} accounts?"
		UI_HEAD=("After an error in one account I continue with the next; there is a summary at the end.")
		UI_COLHEAD=""
		UI_ITEMS=("Without stopping - all in a row" "Ask before each account" "Back")
		UI_CUR=0
		ui_list single || return 1
		case "$UI_CUR" in
			0) ;;
			1) STEP_MODE="yes" ;;
			*) return 1 ;;
		esac
	fi

	# 5) missing PHP version - asked in advance only when running without stopping
	PHP_POLICY="ask"
	if [ -n "$L_WEB_BACKEND" ] && [ "${#SELECTED[@]}" -gt 1 ] && [ "$STEP_MODE" = "no" ]; then
		UI_TITLE="If an account uses a PHP version that $DST_LABEL does not have?"
		UI_HEAD=(
			"Installed here: $(installed_php)"
			"Without the needed version Hestia puts the domain on the default PHP and the site may not work."
		)
		UI_COLHEAD=""
		UI_ITEMS=("Install it automatically (v-add-web-php)" "Do not install - just tell me at the end" "Back")
		UI_CUR=0
		ui_list single || return 1
		case "$UI_CUR" in
			0) PHP_POLICY="auto" ;;
			1) PHP_POLICY="skip" ;;
			*) return 1 ;;
		esac
	fi

	# 6) summary and confirmation - on the normal screen, so that it stays in the history
	ui_leave
	echo
	printf '%sPlan: %s -> %s%s\n' "$C_B" "$SRC_LABEL" "$DST_LABEL" "$C_0"
	shown=0
	for i in "${SELECTED[@]}"; do
		u="${ACC_NAME[$i]}"
		x="${CHOSEN[$u]}"
		names+="$u(${ARC_FILE[$x]}) "
		shown=$((shown + 1))
		# with many accounts the first 20 are shown on the screen; the full list is in the log
		if [ "$shown" -le 20 ]; then
			printf '  %-22s %s  (%s)%s\n' "$u" "${ARC_FILE[$x]}" "$(human "${ARC_SIZE[$x]}")" \
				"$([ -d "$L_HESTIA/data/users/$u" ] && echo "   ${C_Y}over an existing one${C_0}")"
		fi
	done
	[ "$shown" -gt 20 ] && echo "  ... and $((shown - 20)) more"
	echo
	echo "  Accounts:       ${#SELECTED[@]}"
	echo "  Archives total: $(human "$total")"
	echo "  Free here:      $L_BACKUP $(human "$free"),  /home $(human "$(free_bytes /home)")"
	echo "  Copies here:    $([ "$DEL_LOCAL" = yes ] && echo "deleted after a successful restore" || echo "stay in $L_BACKUP")"
	[ "${#SELECTED[@]}" -gt 1 ] \
		&& echo "  Mode:           $([ "$STEP_MODE" = yes ] && echo "with a question before each account" || echo "without stopping")"
	if [ -n "$L_WEB_BACKEND" ]; then
		case "$PHP_POLICY" in
			auto) echo "  Missing PHP:    installed automatically (here: $(installed_php))" ;;
			skip) echo "  Missing PHP:    not installed (here: $(installed_php))" ;;
			*) echo "  Missing PHP:    I ask before installing (here: $(installed_php))" ;;
		esac
	fi
	[ -n "$LOG" ] && echo "  Log:            $LOG"
	log "plan: $names| delete_local=$DEL_LOCAL step=$STEP_MODE php=$PHP_POLICY"

	if [ -z "${STY:-}${TMUX:-}" ]; then
		echo "  ${C_D}Tip: with large archives run the script in screen/tmux - if your SSH session drops, the work stops.${C_0}"
	fi
	echo
	ask_yn "Start?" y
}

#------------------------------- Work --------------------------------------------
# Compares what the domains in the archive use (PHP version, web and proxy template) with
# what this server has. Reads the web.conf of each domain directly from the
# archive. Without this check Hestia silently puts the domain on the default
# PHP when its version is missing.
# A missing PHP version is installed with v-add-web-php according to PHP_POLICY.
# Whatever stays unsolved goes to REQ_NOTES.
check_requirements() {
	local arc="$1" line dom be tpl px ver ans rc dir
	local -A need=()          # version -> the domains that use it
	local -a vers=()
	REQ_NOTES=()

	while IFS= read -r line; do
		dom=$(kv DOMAIN "$line")
		be=$(kv BACKEND "$line")
		tpl=$(kv TPL "$line")
		px=$(kv PROXY "$line")
		[[ "$dom" =~ $RE_NAME ]] || continue

		# separate PHP versions exist only with PHP-FPM; with Apache and mod_php there is nothing to compare
		if [ -n "$L_WEB_BACKEND" ] && [[ "$be" =~ $RE_NAME ]] && [ ! -e "$L_WEBTPL/$L_WEB_BACKEND/$be.tpl" ]; then
			if [[ "$be" =~ ^PHP-([0-9]+)_([0-9]+)$ ]]; then
				ver="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
				need[$ver]+="${need[$ver]:+, }$dom"
			else
				REQ_NOTES+=("$dom: the PHP template '$be' is missing here -> goes to the default PHP")
			fi
		fi
		dir="$L_WEBTPL/$L_WEB_SYSTEM/$L_WEB_BACKEND"
		if [ -n "$L_WEB_SYSTEM" ] && [[ "$tpl" =~ $RE_NAME ]] \
			&& { [ ! -e "$dir/$tpl.tpl" ] || [ ! -e "$dir/$tpl.stpl" ]; }; then
			REQ_NOTES+=("$dom: the web template '$tpl' is missing here -> default is used")
		fi
		dir="$L_WEBTPL/$L_PROXY_SYSTEM"
		if [ -n "$L_PROXY_SYSTEM" ] && [[ "$px" =~ $RE_NAME ]] \
			&& { [ ! -e "$dir/$px.tpl" ] || [ ! -e "$dir/$px.stpl" ]; }; then
			REQ_NOTES+=("$dom: the proxy template '$px' is missing here -> default is used")
		fi
	done < <(tar -xOf "$arc" --wildcards './web/*/*/web.conf' 2> /dev/null)

	[ "${#need[@]}" -gt 0 ] || return 0
	# an array, not "while read": there is a question to the user inside and it must read from the terminal
	mapfile -t vers < <(printf '%s\n' "${!need[@]}" | sort -V)
	for ver in "${vers[@]}"; do
		step "PHP $ver is missing on $DST_LABEL - used by: ${need[$ver]}"
		ans="n"
		case "$PHP_POLICY" in
			auto) ans="y" ;;
			ask) if ask_yn "    Install PHP $ver now (v-add-web-php $ver)?" y; then ans="y"; fi ;;
		esac
		if [ "$ans" = "y" ]; then
			step "Installing PHP $ver (v-add-web-php) - takes a minute or two"
			run_logged "$L_HESTIA/bin/v-add-web-php" "$ver"
			rc=$?
			if [ "$rc" -eq 0 ] && [ -e "$L_WEBTPL/$L_WEB_BACKEND/PHP-${ver/./_}.tpl" ]; then
				step "PHP $ver is installed"
				continue
			fi
			REQ_NOTES+=("PHP $ver could not be installed (code $rc) -> on the default PHP: ${need[$ver]}")
		else
			REQ_NOTES+=("PHP $ver is not installed -> on the default PHP: ${need[$ver]}")
		fi
	done
	return 0
}

# process_account NAME -> 0 on success; on failure fills FAIL_REASON
process_account() {
	local u="$1" x fn sz final part have=0 avail lsize rc downloaded="no" note complete="yes"
	local -a resume=()
	x="${CHOSEN[$u]}"
	fn="${ARC_FILE[$x]}"
	sz="${ARC_SIZE[$x]}"
	final="$L_BACKUP/$fn"
	part="$final.part"
	FAIL_REASON=""
	DONE_NOTE=""

	# a Linux user without a Hestia account -> v-restore-user will refuse
	if [ ! -d "$L_HESTIA/data/users/$u" ] && getent passwd "$u" > /dev/null 2>&1; then
		FAIL_REASON="on $DST_LABEL there is a system user '$u' that is not a Hestia account"
		return 1
	fi

	step "Archive: $fn ($(human "$sz"))"

	# --- 1. download ---
	if [ -e "$final" ]; then
		lsize=$(stat -c %s "$final" 2> /dev/null || echo 0)
		if [ "$lsize" != "$sz" ]; then
			FAIL_REASON="there is already a file $fn with another size in $L_BACKUP - move it or delete it and run again"
			return 1
		fi
		step "Already in $L_BACKUP - not downloading it again"
	else
		if [ -e "$part" ]; then
			have=$(stat -c %s "$part" 2> /dev/null || echo 0)
			if [ "$have" -gt "$sz" ]; then
				rm -f -- "$part"
				have=0
			fi
		fi
		avail=$(free_bytes "$L_BACKUP")
		if [ "${avail:-0}" -lt "$((sz - have))" ]; then
			FAIL_REASON="no space in $L_BACKUP (needed: $(human "$((sz - have))"), free: $(human "${avail:-0}"))"
			return 1
		fi
		if [ "$have" -lt "$sz" ]; then
			if [ "$have" -gt 0 ]; then
				step "Continuing an interrupted download ($(human "$have") of $(human "$sz"))"
				resume=(-a)                # sftp -a = continues a partly downloaded file
			else
				step "Downloading from $SRC_LABEL"
			fi
			sftp "${SFTP_OPTS[@]}" ${resume[@]+"${resume[@]}"} "$SFTP_TARGET:$SRC_BPATH/$fn" "$part"
			rc=$?
			if [ "$rc" -ne 0 ]; then
				FAIL_REASON="the download was interrupted (sftp code $rc) - run it again, it continues from where it stopped"
				return 1
			fi
		fi
		lsize=$(stat -c %s "$part" 2> /dev/null || echo 0)
		if [ "$lsize" != "$sz" ]; then
			FAIL_REASON="the size after the download does not match ($lsize instead of $sz bytes)"
			return 1
		fi
		if ! tar -tf "$part" > /dev/null 2>&1; then
			FAIL_REASON="the downloaded archive is damaged (tar cannot read it) - delete $part and run again"
			return 1
		fi
		chown root:root "$part" 2> /dev/null
		chmod 640 "$part" 2> /dev/null
		mv -f -- "$part" "$final" || {
			FAIL_REASON="cannot rename $part"
			return 1
		}
		downloaded="yes"
		log "  downloaded $fn ($sz bytes)"
	fi

	# --- 2. PHP versions and templates ---
	check_requirements "$final"

	# --- 3. restore ---
	step "Restoring on $DST_LABEL (v-restore-user $u $fn)"
	run_logged "$L_HESTIA/bin/v-restore-user" "$u" "$fn"
	rc=$?
	if [ "$rc" -ne 0 ] && [ "$rc" -ne 17 ]; then
		FAIL_REASON="v-restore-user returned an error (code $rc); the archive stays in $final"
		return 1
	fi
	RESTORED+=("$u")

	# --- 4. comparison with the archive and check of the sites ---
	post_checks "$u" "$final" || complete="no"

	if [ "$rc" -eq 17 ]; then
		DONE_NOTE="restored, but some databases failed - see the output above (the archive stays in $final)"
	elif [ $((${#REQ_NOTES[@]} + ${#POST_NOTES[@]})) -gt 0 ]; then
		DONE_NOTE="restored, but check:"
	fi
	for note in ${REQ_NOTES[@]+"${REQ_NOTES[@]}"} ${POST_NOTES[@]+"${POST_NOTES[@]}"}; do DONE_NOTE+=$'\n'"$note"; done
	[ "$rc" -eq 17 ] && return 0
	if [ "$complete" = "no" ]; then
		DONE_NOTE+=$'\n'"the archive stays in $final, because the comparison found something missing"
		return 0
	fi

	# only a copy downloaded by this script in this run is deleted
	if [ "$DEL_LOCAL" = "yes" ] && [ "$downloaded" = "yes" ]; then
		rm -f -- "$final" && step "Deleted the copy $final"
	fi
	return 0
}

run_batch() {
	local i u x n=0 total="${#SELECTED[@]}" started el ans line stop="no"
	RES_NAME=() RES_STATUS=() RES_NOTE=()
	ui_leave
	for i in "${SELECTED[@]}"; do
		u="${ACC_NAME[$i]}"
		x="${CHOSEN[$u]}"
		n=$((n + 1))
		RES_NAME+=("$u")
		if [ "$stop" = "yes" ]; then
			RES_STATUS+=("stop")
			RES_NOTE+=("not reached (stopped)")
			continue
		fi
		echo
		info "[$n/$total] $u"

		if [ "$STEP_MODE" = "yes" ]; then
			ans=""
			while true; do
				read -r -p "    ${ARC_FILE[$x]} ($(human "${ARC_SIZE[$x]}")) - restore? [Y = yes / n = skip / q = stop] " ans || exit 1
				case "${ans:-y}" in
					y | Y) ans="y" ;;
					n | N) ans="n" ;;
					q | Q) ans="q" ;;
					*) continue ;;
				esac
				break
			done
			if [ "$ans" = "n" ]; then
				RES_STATUS+=("skip")
				RES_NOTE+=("skipped")
				continue
			elif [ "$ans" = "q" ]; then
				RES_STATUS+=("stop")
				RES_NOTE+=("not reached (stopped)")
				stop="yes"
				continue
			fi
		fi

		started=$SECONDS
		if process_account "$u"; then
			el=$((SECONDS - started))
			if [ -n "$DONE_NOTE" ]; then
				RES_STATUS+=("warn")
				RES_NOTE+=("$DONE_NOTE")
				warn "$u: ${DONE_NOTE%%$'\n'*}"
				if [[ "$DONE_NOTE" == *$'\n'* ]]; then
					while IFS= read -r line; do printf '      - %s\n' "$line"; done <<< "${DONE_NOTE#*$'\n'}"
				fi
			else
				RES_STATUS+=("ok")
				RES_NOTE+=("$((el / 60)) min $((el % 60)) sec")
				ok "$u is restored on $DST_LABEL"
			fi
		else
			RES_STATUS+=("fail")
			RES_NOTE+=("$FAIL_REASON")
			err "$u: $FAIL_REASON"
		fi
	done
}

summary() {
	local i mark line n_ok=0 n_warn=0 n_fail=0 n_skip=0 n_stop=0
	echo
	printf '%sResult%s\n' "$C_B" "$C_0"
	for i in "${!RES_NAME[@]}"; do
		case "${RES_STATUS[$i]}" in
			ok)
				mark="${C_G}+${C_0}"
				n_ok=$((n_ok + 1))
				;;
			warn)
				mark="${C_Y}!${C_0}"
				n_warn=$((n_warn + 1))
				;;
			skip)
				mark="${C_D}-${C_0}"
				n_skip=$((n_skip + 1))
				;;
			stop)
				n_stop=$((n_stop + 1))
				log "result: ${RES_NAME[$i]} stop"
				continue
				;;
			*)
				mark="${C_R}x${C_0}"
				n_fail=$((n_fail + 1))
				;;
		esac
		printf '  %s %-22s %s\n' "$mark" "${RES_NAME[$i]}" "${RES_NOTE[$i]%%$'\n'*}"
		if [[ "${RES_NOTE[$i]}" == *$'\n'* ]]; then
			while IFS= read -r line; do printf '        - %s\n' "$line"; done <<< "${RES_NOTE[$i]#*$'\n'}"
		fi
		log "result: ${RES_NAME[$i]} ${RES_STATUS[$i]} ${RES_NOTE[$i]//$'\n'/ | }"
	done
	echo
	[ "$n_stop" -gt 0 ] && printf '  %s- stopped; not reached: %s%s\n' "$C_D" "$n_stop" "$C_0"
	echo "  Successful: $n_ok    with a warning: $n_warn    failed: $n_fail    skipped: $((n_skip + n_stop))"
	[ -n "$LOG" ] && echo "  Full log: $LOG"
	[ $((n_ok + n_warn)) -gt 0 ] \
		&& echo "  Next: \"Report on DNS, Cloudflare and SSL\" in the menu shows where the traffic of each domain ends up."
	[ "$n_fail" -gt 0 ] && ANY_FAILED=1
	return 0
}

# Makes sure the connection to the storage is alive; if it dropped, opens it again
# (SSH asks for the password again). Returns 1 on failure.
ensure_conn() {
	open_ssh && return 0
	warn "$CONN_ERR"
	return 1
}

# plan -> restore -> result for the current SELECTED
# returns 0 if there was work; 1 on cancel
do_restore() {
	plan_restore || return 1
	ensure_conn || return 0
	run_batch
	summary
	return 0
}

wait_enter() {
	local x
	ui_leave
	echo
	read -r -p "Enter to return to the menu... " x || exit 1
}

#------------------------------- Checks after a restore ----------------------------
# Comparison: is everything in the archive (sites, DNS zones, mail domains and mailboxes,
# databases) also here after the restore. Fills VERIFY_LINE (summary) and
# VERIFY_NOTES (what is missing). Returns 1 if something is missing.
verify_account() {
	local u="$1" arc="$2" ud="$L_HESTIA/data/users/$1" kind name line key lst n_arc n_here
	local -A in_arc=() here=() cnt=([web]=0 [dns]=0 [mail]=0 [db]=0) miss=([web]="" [dns]="" [mail]="" [db]="")
	local -a dbs=()
	VERIFY_NOTES=()
	VERIFY_LINE=""
	[ -f "$arc" ] && [ -d "$ud" ] || return 0

	while IFS=/ read -r _ kind name _; do
		[[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || continue          # non-Latin names are not compared
		in_arc["$kind/$name"]=1
		cnt[$kind]=$((cnt[$kind] + 1))
	done < <(tar -tf "$arc" 2> /dev/null | grep -E '^\./(web|dns|mail|db)/[^/]+/' | cut -d/ -f1-3 | LC_ALL=C sort -u)

	for kind in web dns mail; do
		[ -f "$ud/$kind.conf" ] || continue
		while IFS= read -r line; do
			name=$(kv DOMAIN "$line")
			[ -n "$name" ] && here["$kind/$name"]=1
		done < "$ud/$kind.conf"
	done
	if [ -f "$ud/db.conf" ]; then
		while IFS= read -r line; do
			name=$(kv DB "$line")
			[ -n "$name" ] || continue
			here["db/$name"]=1
			[ "$(kv TYPE "$line")" = "mysql" ] && [[ "$name" =~ ^[A-Za-z0-9_]+$ ]] && dbs+=("$name")
		done < "$ud/db.conf"
	fi

	for key in "${!in_arc[@]}"; do
		[ -n "${here[$key]:-}" ] && continue
		kind="${key%%/*}"
		miss[$kind]+="${key#*/} "
	done
	# a service this server does not have at all is not restored - that is not an error of the restore
	if [ -n "${miss[dns]}" ] && [ -z "$L_DNS_SYSTEM" ]; then
		VERIFY_NOTES+=("DNS is not enabled on this server - the zones from the archive were not restored: ${miss[dns]% }")
		miss[dns]=""
	fi
	if [ -n "${miss[mail]}" ] && [ -z "$L_MAIL_SYSTEM" ]; then
		VERIFY_NOTES+=("mail is not enabled on this server - the mail domains were not restored: ${miss[mail]% }")
		miss[mail]=""
	fi
	lst=""
	[ -n "${miss[web]}" ] && lst+="sites: ${miss[web]% }; "
	[ -n "${miss[dns]}" ] && lst+="DNS zones: ${miss[dns]% }; "
	[ -n "${miss[mail]}" ] && lst+="mail domains: ${miss[mail]% }; "
	[ -n "${miss[db]}" ] && lst+="databases: ${miss[db]% }; "
	[ -n "$lst" ] && VERIFY_NOTES+=("MISSING after the restore - ${lst%; }")

	# mailboxes: number in the archive against number here
	n_arc=$(tar -xOf "$arc" --wildcards './mail/*/hestia/*.conf' 2> /dev/null | grep -c "ACCOUNT='")
	n_here=$(cat "$ud"/mail/*.conf 2> /dev/null | grep -c "ACCOUNT='")
	if [ -n "$L_MAIL_SYSTEM" ] && [ "${n_here:-0}" -lt "${n_arc:-0}" ]; then
		VERIFY_NOTES+=("mailboxes: $n_arc in the archive, $n_here here")
		lst="x"
	fi

	# databases without a single table
	if [ "${#dbs[@]}" -gt 0 ]; then
		name=$(printf "'%s'," "${dbs[@]}")
		while read -r key; do
			[ -n "$key" ] && VERIFY_NOTES+=("the database $key has no tables - check whether it was like that on $SRC_LABEL too")
		done < <(
			my_local "SELECT s.schema_name FROM information_schema.schemata s LEFT JOIN information_schema.tables t ON t.table_schema = s.schema_name WHERE s.schema_name IN (${name%,}) GROUP BY s.schema_name HAVING COUNT(t.table_name) = 0" 2> /dev/null
		)
	fi

	VERIFY_LINE="sites ${cnt[web]}, DNS zones ${cnt[dns]}, mail domains ${cnt[mail]} (mailboxes ${n_arc:-0}), databases ${cnt[db]}"
	[ -z "$lst" ]
}

# Checks the sites of an account directly on this server, without waiting for DNS:
# the request is sent to the IP address of the domain here. Fills SITE_ROWS
# ("state|domain|PHP|code|time|note") and SITE_BAD (number with problems).
check_sites() {
	local u="$1" retry="${2:-no}" ud="$L_HESTIA/data/users/$1" line dom ip alias ssl be url url0 host hop code t loc rc out note st sig lhost log a p try
	local hdr body
	local -a res=() names=()
	local -A known=()
	SITE_ROWS=()
	SITE_BAD=0
	command -v curl > /dev/null 2>&1 || return 0
	[ -f "$ud/web.conf" ] || return 0
	tmp_dir || return 0
	body="$TMPD/site.body"
	hdr="$TMPD/site.hdr"

	while IFS= read -r line <&3; do
		dom=$(kv DOMAIN "$line")
		[ -n "$dom" ] || continue
		if ! [[ "$dom" =~ $RE_NAME ]]; then
			SITE_ROWS+=("skip|$dom|-|-|-|name with non-Latin characters - check it by hand")
			continue
		fi
		ip=$(kv IP "$line")
		alias=$(kv ALIAS "$line")
		ssl=$(kv SSL "$line")
		be=$(kv BACKEND "$line")
		be="${be:--}"
		if [ "$(kv SUSPENDED "$line")" = "yes" ]; then
			SITE_ROWS+=("skip|$dom|$be|-|-|suspended")
			continue
		fi
		if ! [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
			SITE_ROWS+=("skip|$dom|$be|-|-|no IPv4 address here")
			continue
		fi
		known=([$dom]=1)
		IFS=', ' read -ra names <<< "$alias"
		for a in ${names[@]+"${names[@]}"}; do [[ "$a" =~ $RE_NAME ]] && known[$a]=1; done

		p=""
		if [ "$ssl" = "yes" ]; then
			[ "$CHECK_HTTPS_PORT" != "443" ] && p=":$CHECK_HTTPS_PORT"
			url="https://$dom$p/"
		else
			[ "$CHECK_HTTP_PORT" != "80" ] && p=":$CHECK_HTTP_PORT"
			url="http://$dom$p/"
		fi
		code="000" t="0" note="" rc=0
		url0="$url"
		for try in 1 2; do
			note=""
			url="$url0"
			: > "$body"
			for hop in 1 2 3 4; do
				host="${url#*://}"
				host="${host%%[:/]*}"
				res=(--resolve "$host:$CHECK_HTTP_PORT:$ip" --resolve "$host:$CHECK_HTTPS_PORT:$ip")
				out=$(curl -sk --noproxy '*' -o "$body" -D "$hdr" --connect-timeout 8 --max-time 25 -A "hestia-pull-check" \
					"${res[@]}" -w '%{http_code} %{time_total} %{redirect_url}' "$url" 2> /dev/null < /dev/null)
				rc=$?
				read -r code t loc <<< "$out"
				code="${code:-000}"
				# a redirect to the same site (http->https, without www->www) is followed; to the outside - not
				if [[ "$code" =~ ^30[12378]$ ]] && [ -n "$loc" ]; then
					lhost="${loc#*://}"
					lhost="${lhost%%[:/]*}"
					if [ -n "$lhost" ] && [ -n "${known[$lhost]:-}" ] && [ "$hop" -lt 4 ]; then
						url="$loc"
						continue
					fi
					note="redirects to ${loc:0:70}"
				fi
				break
			done
			# right after a restore PHP-FPM may still be restarting - one more try
			# (but not when the site simply does not answer in time)
			[ "$retry" = "yes" ] && [ "$try" -eq 1 ] && [ "$rc" -ne 28 ] && [[ "$code" =~ ^(000|502|503|504)$ ]] || break
			sleep 4
		done

		t=$(LC_ALL=C printf '%.2f' "${t:-0}" 2> /dev/null || echo "?")
		sig=$(head -c 200000 "$body" 2> /dev/null | LC_ALL=C sed 's/<[^>]*>//g' | LC_ALL=C grep -a -m1 -oiE \
			'Error establishing a database connection|(Fatal|Parse) error: .{0,90}|Call to undefined function [A-Za-z_0-9\\]+|ionCube (PHP )?Loader.{0,70}(to be|is not) installed|SQLSTATE\[.{0,60}|Access denied for user.{0,40}|No input file specified|^File not found\.' | head -n1)
		if [ "$rc" -ne 0 ] || [ "$code" = "000" ]; then
			st="fail"
			note="no answer from the web server (curl code $rc)"
		elif [[ "$code" =~ ^5 ]]; then
			st="fail"
			note="${sig:-server error}"
			for log in "/var/log/$L_WEB_SYSTEM/domains/$dom.error.log" "/var/log/$L_PROXY_SYSTEM/domains/$dom.error.log"; do
				[ -s "$SYS_ROOT$log" ] || continue
				# only if the log was written to just now - otherwise the last line is from another time
				[ -n "$(find "$SYS_ROOT$log" -mmin -2 2> /dev/null)" ] || continue
				line=$(tail -n 1 "$SYS_ROOT$log" | tr -d '\r' | cut -c1-170)
				[ -n "$line" ] && note+=" | log: $line"
				break
			done
		elif [ -n "$sig" ]; then
			st="fail"
			note="the page shows an error: $sig"
		elif [[ "$code" =~ ^2 ]] || [[ "$code" =~ ^30 ]] || [ "$code" = "401" ]; then
			st="ok"
			[ "$code" = "401" ] && note="asks for a password"
		elif [ "$code" = "400" ] && grep -aqi 'No required SSL certificate' "$body" 2> /dev/null; then
			# Authenticated Origin Pulls: the server requires the Cloudflare certificate
			st="warn"
			note="accepts requests only from Cloudflare (requires its certificate) - check it through Cloudflare"
		elif [ "$code" = "403" ]; then
			st="warn"
			note="empty site or access is restricted (e.g. only for the Cloudflare addresses)"
		else
			st="warn"
			note="${note:-unexpected answer}"
		fi
		[ "$st" != "ok" ] && SITE_BAD=$((SITE_BAD + 1))
		SITE_ROWS+=("$st|$dom|$be|$code|$t|$note")
	done 3< "$ud/web.conf"
	rm -f "$body" "$hdr"
	return 0
}

# If Hestia is set to delay restarts (SCHEDULED_RESTART), after a restore
# the web server does not know about the new domains yet - wait for the queue to run.
wait_web_restart() {
	local q="$L_HESTIA/data/queue/restart.pipe" i=0
	[ "$RESTART_STUCK" = "no" ] || return 0
	grep -qsE 'v-restart-(web|proxy)' "$q" || return 0
	# Hestia goes through the queue every 2 minutes
	step "Hestia delayed the web server restart - waiting for it (up to $RESTART_WAIT sec)"
	while grep -qsE 'v-restart-(web|proxy)' "$q" && [ "$i" -lt "$RESTART_WAIT" ]; do
		sleep 3
		i=$((i + 3))
	done
	if grep -qsE 'v-restart-(web|proxy)' "$q"; then
		RESTART_STUCK="yes"
		warn "The restart has not happened yet - the check of the sites may be inaccurate; run it again from the menu."
		echo "      For the next accounts in this run I will not wait any more."
	fi
	return 0
}

# print_sites all|bad - shows SITE_ROWS as a table
print_sites() {
	local mode="$1" row st dom be code t note mark
	for row in ${SITE_ROWS[@]+"${SITE_ROWS[@]}"}; do
		IFS='|' read -r st dom be code t note <<< "$row"
		[ "$mode" = "bad" ] && { [ "$st" = "ok" ] || [ "$st" = "skip" ]; } && continue
		case "$st" in
			ok) mark="${C_G}+${C_0}" ;;
			skip) mark="${C_D}-${C_0}" ;;
			warn) mark="${C_Y}!${C_0}" ;;
			*) mark="${C_R}x${C_0}" ;;
		esac
		printf '      %s %-34s %-9s %3s  %5ss  %s\n' "$mark" "${dom:0:34}" "$be" "$code" "$t" "$note"
		log "site: $st $dom $be $code ${t}s $note"
	done
}

# Comparison + check of the sites right after the restore of one account.
# Fills POST_NOTES (the problems) and returns 1 if the comparison found something missing.
post_checks() {
	local u="$1" arc="$2" row st dom be code t note total verified=0
	POST_NOTES=()
	if verify_account "$u" "$arc"; then verified=1; fi
	if [ -n "$VERIFY_LINE" ]; then
		if [ "$verified" -eq 1 ]; then step "Comparison with the archive: $VERIFY_LINE - everything is in place"; else step "Comparison with the archive: $VERIFY_LINE"; fi
	fi
	for note in ${VERIFY_NOTES[@]+"${VERIFY_NOTES[@]}"}; do
		printf '      %s!%s %s\n' "$C_Y" "$C_0" "$note"
		POST_NOTES+=("$note")
	done

	wait_web_restart
	check_sites "$u" yes
	total="${#SITE_ROWS[@]}"
	if [ "$total" -gt 0 ]; then
		step "Sites (asked directly here, without DNS): $((total - SITE_BAD)) of $total are fine"
		print_sites bad
		for row in "${SITE_ROWS[@]}"; do
			IFS='|' read -r st dom be code t note <<< "$row"
			{ [ "$st" = "ok" ] || [ "$st" = "skip" ]; } && continue
			POST_NOTES+=("$dom ($be): HTTP $code - $note")
		done
	fi
	[ "$verified" -eq 1 ]
}

# Choice of accounts from THIS server (for the checks) -> LOCAL_SEL. Returns 1 on cancel.
pick_local_users() {
	local title="$1" d u n i
	local -a names=()
	local -A recent=()
	for u in ${RESTORED[@]+"${RESTORED[@]}"}; do recent[$u]=1; done
	UI_ITEMS=() UI_PRESET=()
	for d in "$L_HESTIA"/data/users/*/; do
		[ -d "$d" ] || continue
		u="${d%/}"
		u="${u##*/}"
		[[ "$u" =~ $RE_USER ]] || continue
		n=$(grep -c "DOMAIN='" "$d/web.conf" 2> /dev/null)
		names+=("$u")
		UI_ITEMS+=("$(printf '%-24s %3s sites%s' "$u" "${n:-0}" "$([ -n "${recent[$u]:-}" ] && echo "   restored in this session")")")
		if [ -n "${recent[$u]:-}" ]; then UI_PRESET+=(1); else UI_PRESET+=(0); fi
	done
	LOCAL_SEL=()
	[ "${#names[@]}" -gt 0 ] || {
		UI_PRESET=()
		UI_MSG="There are no Hestia accounts on this server."
		return 1
	}
	UI_TITLE="$title"
	UI_HEAD=("The accounts on $DST_LABEL. Enter with nothing marked takes the account under the cursor.")
	UI_COLHEAD=""
	UI_CUR=0
	ui_list multi || return 1
	for i in "${!UI_MARK[@]}"; do [ "${UI_MARK[i]}" = 1 ] && LOCAL_SEL+=("${names[i]}"); done
	if [ "${#LOCAL_SEL[@]}" -eq 0 ]; then
		[ "$PLAIN" = yes ] && return 1
		LOCAL_SEL=("${names[$UI_CUR]}")
	fi
	return 0
}

# Menu item: check of the sites of chosen accounts
menu_check_sites() {
	local u total bad=0 all=0
	pick_local_users "Check of the sites - without waiting for DNS" || return 1
	ui_leave
	for u in "${LOCAL_SEL[@]}"; do
		echo
		info "Sites of $u"
		check_sites "$u"
		total="${#SITE_ROWS[@]}"
		if [ "$total" -eq 0 ]; then
			echo "      no web domains"
			continue
		fi
		print_sites all
		all=$((all + total))
		bad=$((bad + SITE_BAD))
	done
	echo
	echo "  Checked: $all, with a problem: $bad. The requests were sent directly to this server - DNS is not involved."
	return 0
}

# The A records of a name according to a public DNS server. The local one is no use: after
# a restore it already holds the zones of the accounts and answers with them.
dns_a() {
	local out=""
	if command -v dig > /dev/null 2>&1; then
		out=$(dig +short +time=3 +tries=1 A "$1" "@$DNS_RESOLVER" 2> /dev/null < /dev/null | grep -E '^[0-9.]+$' | tr '\n' ' ')
	elif command -v host > /dev/null 2>&1; then
		out=$(host -W 3 -t A "$1" "$DNS_RESOLVER" 2> /dev/null < /dev/null | awk '/has address/ {print $NF}' | tr '\n' ' ')
	fi
	printf '%s' "${out% }"
}
dns_mx() {
	if command -v dig > /dev/null 2>&1; then
		dig +short +time=3 +tries=1 MX "$1" "@$DNS_RESOLVER" 2> /dev/null < /dev/null
	elif command -v host > /dev/null 2>&1; then
		host -W 3 -t MX "$1" "$DNS_RESOLVER" 2> /dev/null < /dev/null | awk '/mail is handled by/ {print $(NF-1), $NF}'
	fi | LC_ALL=C sort -n | awk 'NR==1 {sub(/\.$/, "", $2); print $2}'
}

# One test request: writes the response headers to a file, returns the HTTP code on stdout.
probe_get() {
	local scheme="$1" host="$2" ip="$3" marker="$4" hdr="$5" port p=""
	if [ "$scheme" = "https" ]; then port="$CHECK_HTTPS_PORT"; else port="$CHECK_HTTP_PORT"; fi
	{ [ "$scheme" = "https" ] && [ "$port" != "443" ]; } || { [ "$scheme" = "http" ] && [ "$port" != "80" ]; } && p=":$port"
	curl -sk --noproxy '*' -o /dev/null -D "$hdr" --connect-timeout 8 --max-time 20 \
		-A "hestia-pull-probe/1.0" --resolve "$host:$port:$ip" \
		-w '%{http_code}' "$scheme://$host$p/$marker" 2> /dev/null < /dev/null
}

# Test request through the public address of a domain: sees whether it goes through Cloudflare
# (by the response headers) and whether it reaches THIS server (looks for it in its log).
# This shows where Cloudflare sends the traffic - DNS does not tell, because
# the A record points to Cloudflare and not to the server.
# A redirect to the same site (www <-> without www, http -> https) is followed, because
# Cloudflare itself may do it, without the request reaching a server.
#   probe_public DOMAIN ADDRESS "alias,alias"
# Fills PROBE_CF (yes|no|blocked), PROBE_HERE (yes|no|unknown|noresp|cferr|redirect),
# PROBE_CODE (the last HTTP code) and PROBE_TO (where it redirects).
probe_public() {
	local dom="$1" ip="$2" marker hdr code log haslog="no" hop host="$1" scheme="https" loc lhost lscheme x got="no" a
	local -a names=()
	local -A same=([$1]=1)
	PROBE_CF="no"
	PROBE_HERE="no"
	PROBE_CODE=""
	PROBE_TO=""
	IFS=', ' read -ra names <<< "${3:-}"
	for a in ${names[@]+"${names[@]}"}; do [[ "$a" =~ $RE_NAME ]] && same[$a]=1; done
	tmp_dir || return 1
	hdr="$TMPD/probe.hdr"
	marker="hestia-pull-probe-$(date +%s)-$RANDOM$RANDOM"

	for hop in 1 2 3; do
		: > "$hdr"
		code=$(probe_get "$scheme" "$host" "$ip" "$marker" "$hdr")
		if { [ -z "$code" ] || [ "$code" = "000" ]; } && [ "$hop" -eq 1 ]; then
			scheme="http"
			: > "$hdr"
			code=$(probe_get "$scheme" "$host" "$ip" "$marker" "$hdr")
		fi
		{ [ -z "$code" ] || [ "$code" = "000" ]; } && break
		got="yes"
		PROBE_CODE="$code"
		PROBE_TO=""
		grep -qi '^cf-ray:' "$hdr" 2> /dev/null && [ "$PROBE_CF" = "no" ] && PROBE_CF="yes"
		grep -qi '^cf-mitigated:' "$hdr" 2> /dev/null && PROBE_CF="blocked"
		[[ "$code" =~ ^30[12378]$ ]] || break
		loc=$(sed -n 's/^[Ll]ocation:[[:space:]]*//p' "$hdr" 2> /dev/null | tr -d '\r' | head -n1)
		[[ "$loc" =~ ^(https?)://([A-Za-z0-9.-]+)(:[0-9]+)?(/.*)?$ ]] || break
		lscheme="${BASH_REMATCH[1]}"
		lhost="${BASH_REMATCH[2]}"
		# the same address -> this is the answer of the site, there is nothing to follow
		{ [ "$lhost" = "$host" ] && [ "$lscheme" = "$scheme" ]; } && break
		PROBE_TO="$lhost"
		[ -n "${same[$lhost]:-}" ] || break          # redirects to another site
		if [ "$lhost" != "$host" ]; then
			x=$(dns_a "$lhost")
			[ -n "$x" ] || break
			ip="${x%% *}"
		fi
		host="$lhost"
		scheme="$lscheme"
	done
	rm -f "$hdr"
	if [ "$got" = "no" ]; then
		PROBE_HERE="noresp"
		return 0
	fi

	sleep 1          # so that the line reaches the log
	for log in "/var/log/$L_PROXY_SYSTEM/domains/$dom.log" "/var/log/$L_WEB_SYSTEM/domains/$dom.log"; do
		[ -f "$SYS_ROOT$log" ] || continue
		haslog="yes"
		grep -qF "$marker" < <(tail -n 3000 "$SYS_ROOT$log" 2> /dev/null) && PROBE_HERE="yes"
	done
	[ "$PROBE_HERE" = "yes" ] && return 0
	if [ "$haslog" = "no" ]; then
		PROBE_HERE="unknown"
	elif [ "$PROBE_CF" != "no" ] && [[ "$PROBE_CODE" =~ ^(52[0-7]|530)$ ]]; then
		# Cloudflare did not reach the server it points to
		PROBE_HERE="cferr"
	elif [ "$PROBE_CF" = "yes" ] && [[ "$PROBE_CODE" =~ ^(403|429|503)$ ]]; then
		# refusal by Cloudflare itself (a rule of its firewall, a rate limit):
		# the request did not reach any server, so nothing is known
		PROBE_CF="blocked"
	elif [[ "$PROBE_CODE" =~ ^30[12378]$ ]] && [ -n "$PROBE_TO" ]; then
		PROBE_HERE="redirect"
	fi
	return 0
}

# what a Cloudflare 52x error means
cf_error_text() {
	case "$1" in
		521) echo "the server behind it refuses the connection (web server stopped or a firewall)" ;;
		522 | 524) echo "the server behind it does not answer in time (a firewall?)" ;;
		523) echo "there is no route to the server behind it" ;;
		525) echo "the SSL connection to the server behind it fails" ;;
		526) echo "it does not accept the certificate of the server behind it - the mode is Full (strict)" ;;
		*) echo "it gets no answer from the server behind it" ;;
	esac
}

# Where a domain goes according to public DNS and a test request (without access to Cloudflare).
# Fills W_WHERE (text), W_KIND (here|else|unk), W_CF (yes|no), W_A (the A records),
# W_STRICT (yes on error 526), W_MODE (empty).
where_by_probe() {
	local dom="$1" alias="$2" a x foreign=""
	W_WHERE="" W_KIND="unk" W_CF="no" W_A="" W_STRICT="no" W_MODE=""
	a=$(dns_a "$dom")
	W_A="$a"
	for x in $a; do [ -n "${HERE_IP[$x]:-}" ] || foreign="$x"; done
	if [ -z "$a" ]; then
		W_WHERE="${C_Y}no A record${C_0}"
		return 0
	fi
	if [ -z "$foreign" ]; then
		W_WHERE="${C_G}points directly here${C_0} ($a)"
		W_KIND="here"
		return 0
	fi
	probe_public "$dom" "$foreign" "$alias"
	x=""
	if [ "$PROBE_CF" != "no" ]; then
		x="through Cloudflare -> "
		W_CF="yes"
	fi
	if [ "$PROBE_HERE" = "yes" ]; then
		W_WHERE="${x}${C_G}arrives HERE${C_0}"
		W_KIND="here"
	elif [ "$PROBE_HERE" = "noresp" ]; then
		W_WHERE="${C_Y}no answer from $foreign - cannot see where it ends up${C_0}"
	elif [ "$PROBE_HERE" = "cferr" ]; then
		W_WHERE="${x}${C_Y}error $PROBE_CODE: $(cf_error_text "$PROBE_CODE")${C_0}"
		[ "$PROBE_CODE" = "526" ] && W_STRICT="yes"
	elif [ "$PROBE_HERE" = "redirect" ]; then
		W_WHERE="${x}${C_Y}redirects to $PROBE_TO - cannot see which server answers${C_0}"
	elif [ "$PROBE_CF" = "blocked" ]; then
		W_WHERE="${x}${C_Y}its protection stopped the test - check by hand${C_0}"
	elif [ "$PROBE_HERE" = "unknown" ]; then
		W_WHERE="${x}${C_Y}there is no log for the domain here - cannot see where it ends up${C_0}"
	else
		W_WHERE="${x}${C_Y}goes to another server${C_0}"
		[ "$PROBE_CF" = "no" ] && W_WHERE+=" ($a)"
		W_KIND="else"
	fi
	log "dns: $dom A=[$a] cf=$PROBE_CF here=$PROBE_HERE code=$PROBE_CODE"
	return 0
}

# Where a domain goes according to its records in Cloudflare - exactly and without test requests.
# Fills the same W_* as where_by_probe; W_MODE is the SSL mode of the zone.
# Returns 1 if the domain is not in an active zone the token has access to.
where_by_api() {
	local dom="${1,,}" z zid f content prox target n=0 px=0 other="" x cn=""
	W_WHERE="" W_KIND="unk" W_CF="no" W_A="" W_STRICT="no" W_MODE=""
	z=$(cf_zone_of "$dom") || return 1
	[ "${CF_ZSTATUS[$z]:-}" = "active" ] || return 1
	zid="${CF_ZID[$z]}"
	cf_zone_records "$zid" || return 1
	f="$TMPD/cfz-$zid.tsv"
	# the name may be a CNAME to another name in the same zone (e.g. www -> the main domain)
	target="$dom"
	cn=$(awk -F'\t' -v n="$dom" '$1 == "CNAME" && $2 == n {print tolower($3) "\t" $4; exit}' "$f")
	if [ -n "$cn" ]; then
		target="${cn%%$'\t'*}"
		target="${target%.}"
		[ "${cn##*$'\t'}" = "true" ] && px=1
	fi
	while IFS=$'\t' read -r content prox; do
		[ -n "$content" ] || continue
		n=$((n + 1))
		W_A+="${W_A:+ }$content"
		[ "$prox" = "true" ] && [ -z "$cn" ] && px=1
		[ -n "${HERE_IP[$content]:-}" ] || other="$content"
	done < <(awk -F'\t' -v n="$target" '$1 == "A" && $2 == n {print $3 "\t" $4}' "$f")
	cf_zone_ssl "$z"
	W_MODE="${CF_ZSSL[$z]:-?}"
	if [ "$n" -eq 0 ]; then
		if [ -n "$cn" ]; then
			W_WHERE="${C_Y}CNAME to $target - there is no A record for it in this zone${C_0}"
		else
			W_WHERE="${C_Y}no A record in Cloudflare${C_0}"
		fi
		return 0
	fi
	x="without proxy -> "
	if [ "$px" -eq 1 ]; then
		x="through Cloudflare -> "
		W_CF="yes"
	fi
	if [ -z "$other" ]; then
		W_WHERE="${x}${C_G}arrives HERE${C_0} ($W_A)"
		W_KIND="here"
	else
		W_WHERE="${x}${C_Y}goes to $other${C_0}"
		W_KIND="else"
	fi
	log "dns: $dom cloudflare zone=$z A=[$W_A] proxied=$px mode=$W_MODE"
	return 0
}

# The MX host of a mail domain and its addresses - from Cloudflare if the domain is there, otherwise from DNS.
# Fills MX_HOST and MX_A.
mail_target() {
	local dom="${1,,}" use_cf="$2" z f
	MX_HOST="" MX_A=""
	if [ "$use_cf" = "yes" ] && z=$(cf_zone_of "$dom") && [ "${CF_ZSTATUS[$z]:-}" = "active" ] && cf_zone_records "${CF_ZID[$z]}"; then
		f="$TMPD/cfz-${CF_ZID[$z]}.tsv"
		MX_HOST=$(awk -F'\t' -v n="$dom" '$1 == "MX" && $2 == n {print ($7 == "" ? 0 : $7) "\t" tolower($3)}' "$f" \
			| LC_ALL=C sort -n | awk -F'\t' 'NR == 1 {sub(/\.$/, "", $2); print $2}')
		if [ -n "$MX_HOST" ]; then
			MX_A=$(awk -F'\t' -v n="$MX_HOST" '$1 == "A" && $2 == n {print $3}' "$f" | tr '\n' ' ')
			MX_A="${MX_A% }"
		fi
	fi
	[ -n "$MX_HOST" ] || MX_HOST=$(dns_mx "$dom")
	[ -n "$MX_HOST" ] && [ -z "$MX_A" ] && MX_A=$(dns_a "$MX_HOST")
	return 0
}

# Menu item: where the traffic of the domains goes now (through Cloudflare too),
# what their certificates here are, lines for a hosts file for a test.
# With a Cloudflare API token the records themselves are read; without one - DNS and a test request.
menu_dns_report() {
	local u ud line dom ip ssl le pub end days note x subj iss alias hl mode
	local n_here=0 n_else=0 n_unk=0 n_cf=0 self=0 le_away=0 mail_away=0 strict=0 strict_self=0 flex=0 use_cf="no" dns_ok="yes" where
	local -a hosts=() names=()
	pick_local_users "Report on DNS, Cloudflare and SSL" || return 1

	# with a token or without
	if [ "$CF_READY" = "yes" ] || [ -n "$CF_TOKEN" ] || { [ "$CF_ASK" = "no" ] && [ -n "$CF_TOKEN_ENV$CF_TOKEN_FILE" ]; }; then
		if cf_connect; then use_cf="yes"; fi
	else
		UI_TITLE="How should I check the domains?"
		UI_HEAD=("With an API token the records in Cloudflare are read - exactly, quickly and without requests to the sites.")
		UI_COLHEAD=""
		UI_ITEMS=(
			"With a Cloudflare API token (the DNS: Read permission is enough)"
			"Without a token - through DNS and with a test request to each domain"
			"Back"
		)
		UI_CUR=0
		ui_list single || return 1
		case "$UI_CUR" in
			0) if cf_connect; then use_cf="yes"; else warn "Continuing without a token."; fi ;;
			1) ;;
			*) return 1 ;;
		esac
	fi
	ui_leave
	echo
	if ! command -v dig > /dev/null 2>&1 && ! command -v host > /dev/null 2>&1; then
		dns_ok="no"
		warn "Neither dig nor host is on this server (apt install dnsutils)."
	elif [ -z "$(dns_a "$DNS_CHECK_NAME")" ]; then
		dns_ok="no"
		warn "No answer from the DNS server $DNS_RESOLVER - check outgoing access to port 53 or set another one with DNS_RESOLVER=..."
	fi
	[ "$dns_ok" = "no" ] && [ "$use_cf" = "no" ] && return 0
	local_ips
	if [ "$use_cf" = "yes" ]; then
		echo "  The domains in Cloudflare are read from its records. For the others a test request is made"
		echo "  through their public address."
	else
		echo "  For a domain that does not point directly here, one test request is made through its public"
		echo "  address - this shows whether it goes through Cloudflare and which server it reaches."
	fi

	for u in "${LOCAL_SEL[@]}"; do
		ud="$L_HESTIA/data/users/$u"
		echo
		info "$u"
		[ -f "$ud/web.conf" ] || continue
		while IFS= read -r line <&3; do
			dom=$(kv DOMAIN "$line")
			[ -n "$dom" ] || continue
			if ! [[ "$dom" =~ $RE_NAME ]]; then
				printf '      %-32s %sname with non-Latin characters - check it by hand%s\n' "${dom:0:32}" "$C_Y" "$C_0"
				n_unk=$((n_unk + 1))
				continue
			fi
			ip=$(kv IP "$line")
			alias=$(kv ALIAS "$line")
			ssl=$(kv SSL "$line")
			le=$(kv LETSENCRYPT "$line")
			pub="$ip"
			[ -n "$ip" ] && pub="${PUBOF[$ip]:-$ip}"

			if [ "$use_cf" = "yes" ] && where_by_api "$dom"; then
				:
			elif [ "$dns_ok" = "yes" ]; then
				where_by_probe "$dom" "$alias"
			else
				W_WHERE="${C_Y}not in Cloudflare with this token, and the DNS server does not answer${C_0}"
				W_KIND="unk" W_CF="no" W_A="" W_STRICT="no" W_MODE=""
			fi
			where="$W_WHERE"
			case "$W_KIND" in
				here) n_here=$((n_here + 1)) ;;
				else) n_else=$((n_else + 1)) ;;
				*) n_unk=$((n_unk + 1)) ;;
			esac
			[ "$W_CF" = "yes" ] && n_cf=$((n_cf + 1))
			[ "$W_STRICT" = "yes" ] && strict=$((strict + 1))

			if [ "$W_KIND" != "here" ] && [ -n "$W_A" ] && [ -n "$pub" ]; then
				hl="$pub  $dom"
				IFS=', ' read -ra names <<< "$alias"
				for x in ${names[@]+"${names[@]}"}; do [[ "$x" =~ $RE_NAME ]] && hl+=" $x"; done
				hosts+=("$hl")
			fi
			[ "$W_KIND" != "here" ] && [ "$ssl" = "yes" ] && [ "$le" = "yes" ] && le_away=$((le_away + 1))

			note="no SSL on the server"
			if [ "$ssl" = "yes" ]; then
				note="SSL"
				[ "$le" = "yes" ] && note="Let's Encrypt"
				if [ -f "$ud/ssl/$dom.crt" ] && command -v openssl > /dev/null 2>&1; then
					subj=$(openssl x509 -noout -subject -nameopt RFC2253 -in "$ud/ssl/$dom.crt" 2> /dev/null)
					iss=$(openssl x509 -noout -issuer -nameopt RFC2253 -in "$ud/ssl/$dom.crt" 2> /dev/null)
					if [ -n "$subj" ] && [ "${subj#subject=}" = "${iss#issuer=}" ]; then
						note="self-signed"
						self=$((self + 1))
					elif [[ "$iss" == *[Cc]loud[Ff]lare\ Origin* ]]; then
						note="Cloudflare Origin CA"
					fi
					end=$(openssl x509 -enddate -noout -in "$ud/ssl/$dom.crt" 2> /dev/null | cut -d= -f2)
					if [ -n "$end" ] && x=$(date -d "$end" +%s 2> /dev/null); then
						days=$(((x - $(date +%s)) / 86400))
						note+=", $days days left"
						# behind Cloudflare in Full mode the certificate is not verified - its expiry does not matter
						if [ "$days" -lt 15 ] && [ "$note" = "${note#self-signed}" ]; then note+=" ${C_Y}(soon!)${C_0}"; fi
					fi
				fi
			fi
			# the SSL mode in Cloudflare (visible only with a token)
			mode=$(cf_mode_name "$W_MODE")
			if [ -n "$mode" ] && [ "$W_CF" = "yes" ]; then
				if [ "$W_MODE" = "strict" ] && [ "$note" != "${note#self-signed}" ]; then
					note+="; Cloudflare: ${C_Y}$mode - will not accept it${C_0}"
					strict_self=$((strict_self + 1))
				elif [ "$W_MODE" = "strict" ] && [ "$ssl" != "yes" ]; then
					note+="; Cloudflare: ${C_Y}$mode - requires SSL on the server${C_0}"
					strict_self=$((strict_self + 1))
				elif [ "$W_MODE" = "flexible" ] || [ "$W_MODE" = "off" ]; then
					note+="; Cloudflare: $mode"
					flex=$((flex + 1))
				else
					note+="; Cloudflare: $mode"
				fi
			fi
			printf '      %-32s %s   [%s]\n' "${dom:0:32}" "$where" "$note"
		done 3< "$ud/web.conf"

		# mail does not go through the Cloudflare proxy - what matters is where the MX record points
		if [ -f "$ud/mail.conf" ]; then
			while IFS= read -r line <&3; do
				dom=$(kv DOMAIN "$line")
				[[ "$dom" =~ $RE_NAME ]] || continue
				mail_target "$dom" "$use_cf"
				if [ -z "$MX_HOST" ]; then
					printf '      %-32s mail: %sno MX record%s\n' "${dom:0:32}" "$C_Y" "$C_0"
					continue
				fi
				where="${C_G}arrives here${C_0}"
				for x in $MX_A; do
					[ -n "${HERE_IP[$x]:-}" ] && continue
					where="${C_Y}goes elsewhere${C_0}"
				done
				[ -n "$MX_A" ] || where="${C_Y}the MX does not resolve${C_0}"
				[ "$where" = "${C_G}arrives here${C_0}" ] || mail_away=$((mail_away + 1))
				printf '      %-32s mail: %s   (MX %s -> %s)\n' "${dom:0:32}" "$where" "$MX_HOST" "${MX_A:-?}"
			done 3< "$ud/mail.conf"
		fi
	done

	echo
	echo "  Arrive here: $n_here    go to another server: $n_else    unclear: $n_unk    (through Cloudflare: $n_cf)"
	if [ "$n_cf" -gt 0 ] && [ "$n_else" -gt 0 ]; then
		echo "  A domain behind Cloudflare is moved by changing its A record to the address of this server - from"
		echo "  its dashboard or from the item \"Cloudflare - change the IP address\" in the main menu."
		echo "  It takes effect at once and is undone just as quickly; the DNS record visitors see does not change."
	fi
	if [ "$strict_self" -gt 0 ]; then
		warn "$strict_self domains are on Full (strict) in Cloudflare, and their certificate here will not be accepted -"
		echo "    after the move they will give error 526. Give them a Cloudflare Origin CA certificate or change the mode to Full."
	elif [ "$self" -gt 0 ]; then
		echo "  Self-signed certificates come with the archives. Behind Cloudflare they work in Full mode"
		echo "  (the certificate is not verified there, and its expiry does not matter); Full (strict) does not accept them."
	fi
	if [ "$flex" -gt 0 ]; then
		echo "  Domains on Flexible/Off: $flex. There Cloudflare comes to the server over HTTP (port 80); if the site"
		echo "  itself redirects to HTTPS, the result is an endless redirect."
	fi
	if [ "$strict" -gt 0 ]; then
		echo "  Error 526: Cloudflare is on Full (strict), and the server it points to gives a certificate"
		echo "  it does not accept. Put a Cloudflare Origin CA certificate on the domain or set the mode back to Full."
	fi
	if [ "$mail_away" -gt 0 ]; then
		echo "  Mail does not go through the proxy: for it the A record of the MX host is changed (grey cloud) and"
		echo "  the change takes effect after the TTL runs out. External mail (e.g. Google) stays as it is."
	fi
	if [ "$le_away" -gt 0 ]; then
		echo "  Domains with Let's Encrypt that do not arrive here yet: $le_away. Their certificate can be"
		echo "  renewed from this server only after the traffic starts to arrive here."
	fi
	# the real address of the visitor: without this the logs and fail2ban have the Cloudflare addresses
	if [ "$n_cf" -gt 0 ] && { [ "$L_WEB_SYSTEM" = "nginx" ] || [ "$L_PROXY_SYSTEM" = "nginx" ]; }; then
		if ! grep -qs '^[[:space:]]*set_real_ip_from' "$SYS_ROOT/etc/nginx/conf.d/cloudflare.inc" \
			|| ! grep -qs 'cloudflare\.inc' "$SYS_ROOT/etc/nginx/nginx.conf"; then
			warn "nginx here does not take the real visitor address from Cloudflare (no /etc/nginx/conf.d/cloudflare.inc"
			echo "    or it is not included in nginx.conf) - the logs and fail2ban will show the Cloudflare addresses."
		fi
	fi
	if [ "${#hosts[@]}" -gt 0 ]; then
		echo
		echo "  To test the sites HERE before the change - add to the hosts file of YOUR computer:"
		printf '      %s\n' "${hosts[@]}"
		echo "  This bypasses Cloudflare, so the browser will warn about the certificate - that is expected."
	fi
	return 0
}

#------------------------------- Aligning --------------------------------------
# The profile (hestia-server-profile.tar.gz) is made on the old server with
# hestia-export.sh and sits next to the archives. Here it is downloaded, compared with this server
# and the differences are applied item by item - each has details and a question
# before a change. Every d_* function finds the differences, every a_* applies them.

# Downloads and unpacks the profile into PDIR. Returns: 0 = ok, 2 = missing, 3 = damaged.
profile_fetch() {
	local tmp bad k v
	[ -n "$PDIR" ] && rm -rf "$PDIR"
	PDIR=$(mktemp -d /tmp/hpull-profile.XXXXXX) || return 3
	tmp="$PDIR/bundle.tar.gz"
	printf 'get %s %s\n' "$SRC_BPATH/$PROFILE_NAME" "$tmp" \
		| sftp -q -b - "${SFTP_OPTS[@]}" "$SFTP_TARGET" > /dev/null 2>&1
	[ -s "$tmp" ] || return 2
	# only regular files and folders under profile/ are accepted
	bad=$(tar -tvzf "$tmp" 2> /dev/null | awk '{
		t = substr($1, 1, 1); n = $NF
		if ((t != "-" && t != "d") || n !~ /^profile(\/|$)/ || n ~ /(^|\/)\.\.(\/|$)/) print "x"
	}' | head -n1)
	if [ -n "$bad" ] || ! tar -xzf "$tmp" -C "$PDIR" --no-same-owner --no-same-permissions 2> /dev/null; then return 3; fi
	rm -f "$tmp"
	[ -f "$PDIR/profile/meta" ] || return 3
	PM=()
	while IFS='=' read -r k v; do
		[[ "$k" =~ ^[A-Z_]+$ ]] && PM[$k]="$v"
	done < "$PDIR/profile/meta"
	return 0
}

# the versions from the profile that exist here too (in /etc/php)
profile_php_versions() {
	local v
	[ -f "$PDIR/profile/php/versions" ] || return 0
	while read -r v; do
		if [[ "$v" =~ ^[0-9]+\.[0-9]+$ ]] && [ -d "$PHP_ETC/$v" ]; then echo "$v"; fi
	done < "$PDIR/profile/php/versions"
}

local_ext_dir() {
	command -v "php$1" > /dev/null 2>&1 || return 0
	"php$1" -r 'echo ini_get("extension_dir");' 2> /dev/null < /dev/null
}

# configuration test and restart of PHP-FPM for a given version
restart_fpm() {
	local v="$1"
	if command -v "php-fpm$v" > /dev/null 2>&1 && ! "php-fpm$v" -t > /dev/null 2>&1; then
		warn "php-fpm$v -t gives an error - NOT restarting PHP $v (see: php-fpm$v -t)"
		return 1
	fi
	systemctl restart "php$v-fpm" > /dev/null 2>&1 || service "php$v-fpm" restart > /dev/null 2>&1
}

# query to the local MySQL/MariaDB as root (with the access Hestia has set up)
my_local() {
	local bin
	bin=$(command -v mariadb || command -v mysql) || return 1
	if "$bin" -N -B -e "SELECT 1" > /dev/null 2>&1; then
		"$bin" -N -B -e "$1"
	elif [ -r "$L_HESTIA/conf/.mysql.localhost" ]; then
		"$bin" --defaults-extra-file="$L_HESTIA/conf/.mysql.localhost" -N -B -e "$1"
	else
		return 1
	fi
}

# can the package be installed with apt on this server
apt_available() {
	local c
	c=$(apt-cache policy "$1" 2> /dev/null | awk '/Candidate:/ {print $2; exit}')
	[ -n "$c" ] && [ "$c" != "(none)" ]
}

# installs packages with apt (already confirmed by the user)
apt_install() {
	run_logged apt-get -qq update
	DEBIAN_FRONTEND=noninteractive run_logged apt-get -y -q \
		-o Dpkg::Options::=--force-confold install "$@"
}

# --- PHP versions --------------------------------------------------------------
d_php_versions() {
	local v
	D_VERS=()
	[ -n "$L_WEB_BACKEND" ] && [ -f "$PDIR/profile/php/versions" ] || return 0
	while read -r v; do
		[[ "$v" =~ ^[0-9]+\.[0-9]+$ ]] || continue
		[ -e "$L_WEBTPL/$L_WEB_BACKEND/PHP-${v/./_}.tpl" ] || D_VERS+=("$v")
	done < "$PDIR/profile/php/versions"
	return 0
}
a_php_versions() {
	local v rc
	d_php_versions
	[ "${#D_VERS[@]}" -gt 0 ] || return 0
	echo "    $SRC_LABEL has them, this server does not: ${D_VERS[*]}"
	ask_yn "    Install them (v-add-web-php)?" y || return 0
	for v in "${D_VERS[@]}"; do
		step "Installing PHP $v - takes a minute or two"
		run_logged "$L_HESTIA/bin/v-add-web-php" "$v"
		rc=$?
		if [ "$rc" -eq 0 ] && [ -e "$L_WEBTPL/$L_WEB_BACKEND/PHP-${v/./_}.tpl" ]; then
			ok "PHP $v is installed"
			jlog phpver "$v"
		else
			REPORT+=("PHP $v could not be installed (v-add-web-php returned $rc)")
		fi
	done
}

# --- PHP packages ----------------------------------------------------------------
d_php_packages() {
	local p
	local -A have=()
	D_PKGS=()
	[ -f "$PDIR/profile/php/packages" ] || return 0
	command -v dpkg-query > /dev/null 2>&1 || return 0
	while read -r p; do
		[ -n "$p" ] && have[$p]=1
	done < <(dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\n' 'php*' 2> /dev/null | awk -F'\t' '$1 ~ /^ii/ {print $2}')
	while read -r p; do
		[[ "$p" =~ ^php([0-9]+\.[0-9]+)(-[a-z0-9][a-z0-9.+-]*)?$ ]] || continue
		[ -d "$PHP_ETC/${BASH_REMATCH[1]}" ] || continue        # this version is not here -> item "PHP versions"
		[ -n "${have[$p]:-}" ] || D_PKGS+=("$p")
	done < "$PDIR/profile/php/packages"
	return 0
}
a_php_packages() {
	local p v
	local -a avail=() missing=()
	local -A vers=()
	d_php_packages
	[ "${#D_PKGS[@]}" -gt 0 ] || return 0
	for p in "${D_PKGS[@]}"; do
		if apt_available "$p"; then avail+=("$p"); else missing+=("$p"); fi
	done
	if [ "${#missing[@]}" -gt 0 ]; then
		echo "    Not in the apt sources here: ${missing[*]}"
		REPORT+=("PHP packages apt cannot find here: ${missing[*]}")
	fi
	[ "${#avail[@]}" -gt 0 ] || return 0
	echo "    To install (${#avail[@]}): ${avail[*]}"
	ask_yn "    Install them with apt?" y || return 0
	if apt_install "${avail[@]}"; then
		ok "Installed: ${#avail[@]} packages"
		jlog apt "${avail[*]}"
	else
		REPORT+=("apt returned an error when installing the PHP packages - see the output above")
	fi
	for p in "${avail[@]}"; do
		[[ "$p" =~ ^php([0-9]+\.[0-9]+) ]] && vers[${BASH_REMATCH[1]}]=1
	done
	for v in "${!vers[@]}"; do restart_fpm "$v"; done
}

# --- PHP extensions and .ini from outside apt ------------------------------------
# 0 if the extension a given .ini loads is available here or comes with the profile
ini_ext_available() {
	local e
	e=$(sed -nE 's/^[[:space:]]*(zend_)?extension[[:space:]]*=[[:space:]]*"?([^";[:space:]]+)"?.*/\2/p' "$1" | head -n1)
	[ -n "$e" ] || return 1
	if [[ "$e" == /* ]]; then
		[ -e "$e" ] || [ -f "$PDIR/profile/php/$2/abs-ext/${e##*/}" ]
	else
		e="${e%.so}.so"
		[ -e "$3/$e" ] || [ -f "$PDIR/profile/php/$2/unpackaged/$e" ]
	fi
}
d_php_extra() {
	local v so name ref_ext loc_ext path sapi f mod arch
	local -A seen=()
	D_EXTRA=() D_SKIP=()
	arch=$(dpkg --print-architecture 2> /dev/null || uname -m)
	while read -r v; do
		ref_ext=$(head -n1 "$PDIR/profile/php/$v/extension_dir" 2> /dev/null)
		loc_ext=$(local_ext_dir "$v")
		# .so in extension_dir that are not from an apt package
		for so in "$PDIR/profile/php/$v/unpackaged"/*.so; do
			[ -f "$so" ] || continue
			name="${so##*/}"
			[[ "$name" =~ ^[A-Za-z0-9._+-]+$ ]] || continue
			[ -n "$loc_ext" ] && [ -e "$loc_ext/$name" ] && continue
			if [ -n "$loc_ext" ] && [ "${ref_ext##*/}" = "${loc_ext##*/}" ] && [ "${PM[ARCH]:-}" = "$arch" ]; then
				D_EXTRA+=("so|$v|$name")
			else
				D_SKIP+=("PHP $v: $name - different architecture or PHP API here, install it by hand")
			fi
		done
		# extensions by absolute path (e.g. ionCube in /usr/local)
		if [ -f "$PDIR/profile/php/$v/abs-ext.list" ]; then
			while IFS= read -r path; do
				[[ "$path" =~ ^/(usr|opt)/[A-Za-z0-9._/+-]+\.so$ ]] || continue
				[[ "$path" == *..* ]] && continue
				[ -e "$path" ] && continue
				[ -f "$PDIR/profile/php/$v/abs-ext/${path##*/}" ] || continue
				[ -n "${seen[$path]:-}" ] && continue
				seen[$path]=1
				if [ "${PM[ARCH]:-}" = "$arch" ]; then
					D_EXTRA+=("abs|$v|$path")
				else
					D_SKIP+=("PHP $v: $path - different architecture here, install it by hand")
				fi
			done < "$PDIR/profile/php/$v/abs-ext.list"
		fi
		for sapi in fpm cli; do
			[ -d "$PHP_ETC/$v/$sapi/conf.d" ] || continue
			# .ini files placed by hand directly in conf.d
			for f in "$PDIR/profile/php/$v/$sapi-conf.d"/*.ini; do
				[ -f "$f" ] || continue
				name="${f##*/}"
				[[ "$name" =~ ^[A-Za-z0-9._+-]+\.ini$ ]] || continue
				[ -e "$PHP_ETC/$v/$sapi/conf.d/$name" ] || D_EXTRA+=("ini|$v|$sapi|$name")
			done
			# modules enabled through mods-available whose .ini does not come from a package
			[ -f "$PDIR/profile/php/$v/$sapi-conf.d.list" ] || continue
			while IFS= read -r name; do
				[[ "$name" =~ ^[0-9]+-([A-Za-z0-9._+-]+)\.ini$ ]] || continue
				mod="${BASH_REMATCH[1]}"
				[ -e "$PHP_ETC/$v/$sapi/conf.d/$name" ] && continue
				[ -e "$PHP_ETC/$v/mods-available/$mod.ini" ] && continue
				f="$PDIR/profile/php/$v/mods-available/$mod.ini"
				[ -f "$f" ] || continue
				[ -n "${seen[$v/$mod]:-}" ] && continue
				ini_ext_available "$f" "$v" "$loc_ext" || continue
				seen[$v/$mod]=1
				D_EXTRA+=("mod|$v|$mod")
			done < "$PDIR/profile/php/$v/$sapi-conf.d.list"
		done
	done < <(profile_php_versions)
	return 0
}
a_php_extra() {
	local item kind v a b loc_ext
	local -A vers=()
	d_php_extra
	for item in ${D_SKIP[@]+"${D_SKIP[@]}"}; do
		echo "    Cannot do automatically - $item"          # appears in the final list too
	done
	[ "${#D_EXTRA[@]}" -gt 0 ] || return 0
	for item in "${D_EXTRA[@]}"; do
		IFS='|' read -r kind v a b <<< "$item"
		case "$kind" in
			so) echo "    PHP $v: extension $a" ;;
			abs) echo "    PHP $v: extension $a" ;;
			ini) echo "    PHP $v ($a): file conf.d/$b" ;;
			mod) echo "    PHP $v: module $a (mods-available + enabling)" ;;
		esac
	done
	echo "    The binary files are copied as they are on $SRC_LABEL (same architecture and PHP API)."
	ask_yn "    Copy them?" y || return 0
	for item in "${D_EXTRA[@]}"; do
		IFS='|' read -r kind v a b <<< "$item"
		vers[$v]=1
		case "$kind" in
			so)
				loc_ext=$(local_ext_dir "$v")
				[ -n "$loc_ext" ] && [ -d "$loc_ext" ] \
					&& install -m 644 "$PDIR/profile/php/$v/unpackaged/$a" "$loc_ext/$a" \
					&& jlog file "$loc_ext/$a" "$v"
				;;
			abs)
				mkdir -p "${a%/*}"
				install -m 644 "$PDIR/profile/php/$v/abs-ext/${a##*/}" "$a" && jlog file "$a" "$v"
				;;
			ini)
				install -m 644 "$PDIR/profile/php/$v/$a-conf.d/$b" "$PHP_ETC/$v/$a/conf.d/$b" \
					&& jlog file "$PHP_ETC/$v/$a/conf.d/$b" "$v"
				;;
			mod)
				install -m 644 "$PDIR/profile/php/$v/mods-available/$a.ini" "$PHP_ETC/$v/mods-available/$a.ini" \
					&& jlog file "$PHP_ETC/$v/mods-available/$a.ini" "$v" \
					&& phpenmod -v "$v" "$a" > /dev/null 2>&1 \
					&& jlog phpmod "$v" "$a"
				;;
		esac || REPORT+=("PHP $v: could not copy $a${b:+/$b}")
	done
	for v in "${!vers[@]}"; do restart_fpm "$v"; done
	ok "Copied: ${#D_EXTRA[@]}"
}

# --- php.ini ----------------------------------------------------------------------
# the lines with settings from an .ini file, without comments and empty lines
ini_pairs() {
	grep -Ev '^[[:space:]]*(;|#|$)' "$1" 2> /dev/null \
		| sed -E 's/^[[:space:]]+//; s/[[:space:]]*=[[:space:]]*/=/; s/[[:space:]]+$//' | LC_ALL=C sort
}
# ini_diff FILE_FROM_PROFILE LOCAL_FILE MAX_LINES -> "key: here -> on the old server"
ini_diff() {
	awk -v max="$3" '
		function kv(line,   p) {
			p = index(line, "=")
			if (!p) { k = line; v = "" } else { k = substr(line, 1, p - 1); v = substr(line, p + 1) }
		}
		FNR == NR { kv($0); ref[k] = v; next }
		{ kv($0); loc[k] = v }
		END {
			n = 0
			for (k in ref) if (!(k in loc) || loc[k] != ref[k]) {
				if (n++ < max) printf "        %s:  %s  ->  %s\n", k, ((k in loc) ? loc[k] : "(none)"), ref[k]
			}
			for (k in loc) if (!(k in ref)) {
				if (n++ < max) printf "        %s:  %s  ->  (none)\n", k, loc[k]
			}
			if (n > max) printf "        ... and %d more\n", n - max
		}' <(ini_pairs "$1") <(ini_pairs "$2")
}
d_php_ini() {
	local v sapi ref loc
	D_INI=()
	while read -r v; do
		for sapi in fpm cli; do
			ref="$PDIR/profile/php/$v/$sapi/php.ini"
			loc="$PHP_ETC/$v/$sapi/php.ini"
			[ -f "$ref" ] && [ -f "$loc" ] || continue
			cmp -s <(ini_pairs "$ref") <(ini_pairs "$loc") || D_INI+=("$v|$sapi")
		done
	done < <(profile_php_versions)
	return 0
}
a_php_ini() {
	local item v sapi ref loc bak good
	d_php_ini
	[ "${#D_INI[@]}" -gt 0 ] || return 0
	for item in "${D_INI[@]}"; do
		IFS='|' read -r v sapi <<< "$item"
		ref="$PDIR/profile/php/$v/$sapi/php.ini"
		loc="$PHP_ETC/$v/$sapi/php.ini"
		echo "    PHP $v ($sapi) - here -> on $SRC_LABEL:"
		ini_diff "$ref" "$loc" 14
		ask_yn "    Replace $loc with the one from $SRC_LABEL?" y || continue
		bak="$loc.before-hestia-pull-$(date +%Y%m%d-%H%M%S)"
		if ! cp -p "$loc" "$bak" || ! install -m 644 "$ref" "$loc"; then
			REPORT+=("php.ini for PHP $v ($sapi): could not replace it")
			continue
		fi
		good="yes"
		if [ "$sapi" = "fpm" ]; then
			if command -v "php-fpm$v" > /dev/null 2>&1 && ! "php-fpm$v" -t > /dev/null 2>&1; then good="no"; fi
		else
			if command -v "php$v" > /dev/null 2>&1 && ! "php$v" -v > /dev/null 2>&1; then good="no"; fi
		fi
		if [ "$good" = "no" ]; then
			cp -p "$bak" "$loc"
			REPORT+=("php.ini for PHP $v ($sapi): PHP does not accept it - put the old one back")
			warn "PHP $v does not accept the new php.ini - put the old one back."
			continue
		fi
		[ "$sapi" = "fpm" ] && restart_fpm "$v"
		jlog phpini "$loc" "$bak" "$v" "$sapi"
		ok "php.ini for PHP $v ($sapi) is replaced; the old one is in $bak"
	done
}

# --- default PHP ---------------------------------------------------------------------
d_php_default() {
	local ref loc="" f
	D_DEF="" D_DEF_LOC=""
	[ -n "$L_WEB_BACKEND" ] || return 0
	ref=$(head -n1 "$PDIR/profile/php/default_web" 2> /dev/null)
	[[ "$ref" =~ ^[0-9]+\.[0-9]+$ ]] || return 0
	for f in "$PHP_ETC"/*/fpm/pool.d/www.conf; do
		[ -e "$f" ] || continue
		loc="${f#"$PHP_ETC"/}"
		loc="${loc%%/*}"
	done
	if [ -n "$loc" ] && [ "$loc" != "$ref" ]; then
		D_DEF="$ref"
		D_DEF_LOC="$loc"
	fi
	return 0
}
a_php_default() {
	d_php_default
	[ -n "$D_DEF" ] || return 0
	echo "    Domains with the PHP template \"default\" run on the default version:"
	echo "    on $SRC_LABEL it is $D_DEF, here it is $D_DEF_LOC."
	if [ ! -e "$L_WEBTPL/$L_WEB_BACKEND/PHP-${D_DEF/./_}.tpl" ]; then
		echo "    PHP $D_DEF is not installed here - do the item \"PHP versions\" first."
		REPORT+=("the default PHP stays $D_DEF_LOC (on $SRC_LABEL it is $D_DEF, which is not here)")
		return 0
	fi
	echo "    The change (v-change-sys-php) rebuilds all sites here and restarts the web server."
	ask_yn "    Change the default version to $D_DEF?" n || {
		REPORT+=("the default PHP stays $D_DEF_LOC (on $SRC_LABEL it is $D_DEF)")
		return 0
	}
	if run_logged "$L_HESTIA/bin/v-change-sys-php" "$D_DEF"; then
		ok "The default PHP is now $D_DEF"
		jlog phpdefault "$D_DEF_LOC" "$D_DEF"
	else
		REPORT+=("v-change-sys-php $D_DEF returned an error")
	fi
}

# --- Hestia templates and hosting packages ----------------------------------------------
d_templates() {
	local base="$PDIR/profile/hestia/templates" f rel sub name
	D_TPL=()
	[ -d "$base" ] || return 0
	while IFS= read -r f; do
		rel="${f#"$base"/}"
		[[ "$rel" =~ ^[A-Za-z0-9._/+-]+$ ]] || continue
		[[ "$rel" == *..* ]] && continue
		sub="${rel%/*}"
		name="${rel##*/}"
		[ -d "$L_HESTIA/data/templates/$sub" ] || continue        # this service is not here (e.g. apache2)
		# the templates for the PHP versions themselves come with v-add-web-php
		if [ "$sub" = "web/php-fpm" ] && [[ "$name" =~ ^(PHP-[0-9]+_[0-9]+|default|no-php|socket)\.tpl$ ]]; then continue; fi
		[ -e "$L_HESTIA/data/templates/$rel" ] || D_TPL+=("$rel")
	done < <(find "$base" -type f | LC_ALL=C sort)
	return 0
}
a_templates() {
	local rel mode n=0
	d_templates
	[ "${#D_TPL[@]}" -gt 0 ] || return 0
	echo "    On $SRC_LABEL but missing here (${#D_TPL[@]}):"
	for rel in "${D_TPL[@]}"; do
		n=$((n + 1))
		[ "$n" -le 15 ] && echo "        $rel"
	done
	[ "$n" -gt 15 ] && echo "        ... and $((n - 15)) more"
	echo "    Only the missing ones are copied - an existing template is not overwritten."
	ask_yn "    Copy them?" y || return 0
	for rel in "${D_TPL[@]}"; do
		mode=644
		[[ "$rel" == *.sh ]] && mode=755
		if install -m "$mode" "$PDIR/profile/hestia/templates/$rel" "$L_HESTIA/data/templates/$rel"; then
			jlog file "$L_HESTIA/data/templates/$rel"
		else
			REPORT+=("could not copy the template $rel")
		fi
	done
	ok "Templates copied: ${#D_TPL[@]}"
}
d_hpkgs() {
	local f name
	D_HPKG=()
	for f in "$PDIR/profile/hestia/packages"/*.pkg; do
		[ -f "$f" ] || continue
		name="${f##*/}"
		[[ "$name" =~ ^[A-Za-z0-9._-]+\.pkg$ ]] || continue
		[ -e "$L_HESTIA/data/packages/$name" ] || D_HPKG+=("$name")
	done
	return 0
}
a_hpkgs() {
	local name ref="$L_HESTIA/data/packages/default.pkg"
	d_hpkgs
	[ "${#D_HPKG[@]}" -gt 0 ] || return 0
	echo "    Hosting packages missing here: ${D_HPKG[*]}"
	ask_yn "    Copy them?" y || return 0
	for name in "${D_HPKG[@]}"; do
		if install -m 660 "$PDIR/profile/hestia/packages/$name" "$L_HESTIA/data/packages/$name"; then
			[ -e "$ref" ] && chown --reference="$ref" "$L_HESTIA/data/packages/$name" 2> /dev/null
			[ -e "$ref" ] && chmod --reference="$ref" "$L_HESTIA/data/packages/$name" 2> /dev/null
			jlog file "$L_HESTIA/data/packages/$name"
		else
			REPORT+=("could not copy the hosting package $name")
		fi
	done
	ok "Hosting packages copied: ${#D_HPKG[@]}"
}

# --- MySQL / MariaDB ---------------------------------------------------------------------
d_mysql() {
	local k v
	local -A known=()
	RV=() LV=() D_MYC=() D_MYS=() D_MYX=() D_MYX_SKIP=() D_MYNOTE=()
	[ -s "$PDIR/profile/db/mysql/variables" ] || return 0
	while IFS=$'\t' read -r k v; do
		[[ "$k" =~ ^[A-Za-z0-9_]+$ ]] && RV[$k]="$v"
	done < "$PDIR/profile/db/mysql/variables"
	while IFS=$'\t' read -r k v; do
		[[ "$k" =~ ^[A-Za-z0-9_]+$ ]] && LV[$k]="$v"
	done < <(my_local "SHOW GLOBAL VARIABLES" 2> /dev/null)
	if [ "${#LV[@]}" -eq 0 ]; then
		D_MYNOTE+=("no access to MySQL/MariaDB on this server - the database settings were not compared")
		return 0
	fi
	for k in "${MY_COMPAT[@]}"; do
		if [ -n "${RV[$k]+x}" ] && [ -n "${LV[$k]+x}" ] && [ "${RV[$k]}" != "${LV[$k]}" ]; then D_MYC+=("$k"); fi
	done
	for k in "${MY_SIZING[@]}"; do
		if [ -n "${RV[$k]+x}" ] && [ -n "${LV[$k]+x}" ] && [ "${RV[$k]}" != "${LV[$k]}" ]; then D_MYS+=("$k"); fi
	done
	# everything else given explicitly in my.cnf on the old server (the list comes from
	# hestia-export.sh; an older profile does not have it and this group is empty)
	if [ -s "$PDIR/profile/db/mysql/explicit" ]; then
		for k in "${MY_COMPAT[@]}" "${MY_SIZING[@]}"; do known[$k]=1; done
		while read -r k; do
			[[ "$k" =~ ^[a-z0-9_]+$ ]] || continue
			# an option like skip-foo or disable-foo matches the variable foo
			if [ -z "${RV[$k]+x}" ]; then
				v="${k#skip_}"
				v="${v#disable_}"
				v="${v#enable_}"
				[ -n "${RV[$v]+x}" ] && k="$v"
			fi
			[ -n "${RV[$k]+x}" ] && [ -n "${LV[$k]+x}" ] || continue      # not a variable here or there
			[ -n "${known[$k]:-}" ] && continue
			known[$k]=1
			[ "${RV[$k]}" != "${LV[$k]}" ] || continue
			if [[ "$k" =~ $MY_NEVER ]]; then D_MYX_SKIP+=("$k"); else D_MYX+=("$k"); fi
		done < "$PDIR/profile/db/mysql/explicit"
	fi
	# these cannot be changed on a running database - they are only reported
	for k in lower_case_table_names innodb_page_size; do
		if [ -n "${RV[$k]+x}" ] && [ -n "${LV[$k]+x}" ] && [ "${RV[$k]}" != "${LV[$k]}" ]; then
			D_MYNOTE+=("database: $k is ${LV[$k]} here and ${RV[$k]} on $SRC_LABEL - it cannot be changed on a running database")
		fi
	done
	return 0
}
# Writes the given keys (with the values from the old server) to a separate .cnf file
# in the last !includedir folder of my.cnf, so that they also apply after a restart.
# Returns 2 if my.cnf has no !includedir.
mysql_dropin_path() {
	local dir
	dir=$(sed -n 's/^!includedir[[:space:]]\{1,\}//p' "$MYSQL_MAIN_CNF" 2> /dev/null | tail -n1)
	dir="${dir%/}"
	[ -n "$dir" ] && [ -d "$dir" ] || return 2
	MYSQL_DROPIN="$dir/zz-hestia-pull.cnf"
}
# removes the given keys from the file; if none is left, deletes the file itself
mysql_dropin_remove() {
	local k line left=0
	local -A drop=()
	mysql_dropin_path || return 0
	[ -f "$MYSQL_DROPIN" ] || return 0
	for k in "$@"; do drop[$k]=1; done
	: > "$MYSQL_DROPIN.new"
	while IFS= read -r line; do
		if [[ "$line" =~ ^([a-z0-9_]+)[[:space:]]*= ]]; then
			[ -n "${drop[${BASH_REMATCH[1]}]:-}" ] && continue
			left=$((left + 1))
		fi
		printf '%s\n' "$line" >> "$MYSQL_DROPIN.new"
	done < "$MYSQL_DROPIN"
	if [ "$left" -eq 0 ]; then
		rm -f "$MYSQL_DROPIN" "$MYSQL_DROPIN.new" "$MYSQL_DROPIN.bak"
	else
		mv -f "$MYSQL_DROPIN.new" "$MYSQL_DROPIN" && chmod 644 "$MYSQL_DROPIN"
	fi
}
# puts KEY = VALUE in the file (when going back to a value from an earlier alignment)
mysql_dropin_put() {
	local k="$1" v="$2" line found="no"
	mysql_dropin_path || return 0
	[[ "$v" =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || v="\"$v\""
	if [ -f "$MYSQL_DROPIN" ]; then
		: > "$MYSQL_DROPIN.new"
		while IFS= read -r line; do
			if [[ "$line" =~ ^([a-z0-9_]+)[[:space:]]*= ]] && [ "${BASH_REMATCH[1]}" = "$k" ]; then
				line="$k = $v"
				found="yes"
			fi
			printf '%s\n' "$line" >> "$MYSQL_DROPIN.new"
		done < "$MYSQL_DROPIN"
	else
		printf '%s\n' "# Created by hestia-pull.sh - settings aligned with the old server." "[mysqld]" > "$MYSQL_DROPIN.new"
	fi
	[ "$found" = "yes" ] || printf '%s\n' "$k = $v" >> "$MYSQL_DROPIN.new"
	mv -f "$MYSQL_DROPIN.new" "$MYSQL_DROPIN" && chmod 644 "$MYSQL_DROPIN"
}
mysql_dropin_write() {
	local k line
	local -A cur=()
	mysql_dropin_path || return 2
	rm -f "$MYSQL_DROPIN.bak"
	if [ -f "$MYSQL_DROPIN" ]; then
		cp -p "$MYSQL_DROPIN" "$MYSQL_DROPIN.bak"
		while IFS= read -r line; do
			if [[ "$line" =~ ^([a-z0-9_]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then cur[${BASH_REMATCH[1]}]="${BASH_REMATCH[2]}"; fi
		done < "$MYSQL_DROPIN"
	fi
	for k in "$@"; do
		if [[ "${RV[$k]}" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then cur[$k]="${RV[$k]}"; else cur[$k]="\"${RV[$k]}\""; fi
	done
	{
		echo "# Created by hestia-pull.sh - settings aligned with the old server (${PM[HOSTNAME]:-?})."
		echo "# To remove them: delete this file and restart the database."
		echo "[mysqld]"
		while IFS= read -r k; do echo "$k = ${cur[$k]}"; done < <(printf '%s\n' "${!cur[@]}" | LC_ALL=C sort)
	} > "$MYSQL_DROPIN.new" && mv -f "$MYSQL_DROPIN.new" "$MYSQL_DROPIN" && chmod 644 "$MYSQL_DROPIN"
}
mysql_dropin_rollback() {
	if [ -f "$MYSQL_DROPIN.bak" ]; then mv -f "$MYSQL_DROPIN.bak" "$MYSQL_DROPIN"; else rm -f "$MYSQL_DROPIN"; fi
}
mysql_restart() {
	local svc="mysql" i
	systemctl cat mariadb.service > /dev/null 2>&1 && svc="mariadb"
	# systemctl waits for the database to start (with a large database this can take minutes) or
	# to give up - so its result is used, not a short count
	systemctl restart "$svc" > /dev/null 2>&1 || return 1
	for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
		my_local "SELECT 1" > /dev/null 2>&1 && return 0
		sleep 2
	done
	return 1
}
# Applies the given variables with the values from the old server: first live
# (SET GLOBAL - so the database itself rejects a value it does not accept), then
# writes them to a .cnf file. Those read only at startup need a restart - if
# the database does not start with them, they are removed.
mysql_apply() {
	local k rv val out
	local -a live=() boot=() bad=()
	for k in "$@"; do
		rv="${RV[$k]}"
		if ! [[ "$rv" =~ ^[A-Za-z0-9_,.:+=\ -]*$ ]]; then
			bad+=("$k (unusual value)")
			continue
		fi
		if [[ "$rv" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then val="$rv"; else val="'$rv'"; fi
		if out=$(my_local "SET GLOBAL $k = $val" 2>&1); then
			live+=("$k")
		elif grep -qi 'read only' <<< "$out"; then
			boot+=("$k")
		else
			bad+=("$k (${out##*: })")
		fi
	done
	[ "${#live[@]}" -gt 0 ] && ok "In effect at once: ${live[*]}"
	for k in ${live[@]+"${live[@]}"}; do jlog my "$k" "${LV[$k]:-}" "${RV[$k]:-}"; done
	[ "${#bad[@]}" -gt 0 ] && {
		warn "The database here does not accept them: ${bad[*]}"
		REPORT+=("database: not applied - ${bad[*]}")
	}
	[ $((${#live[@]} + ${#boot[@]})) -gt 0 ] || return 0

	if ! mysql_dropin_write ${live[@]+"${live[@]}"} ${boot[@]+"${boot[@]}"}; then
		warn "There is no !includedir in $MYSQL_MAIN_CNF - the settings apply only until the database restarts."
		REPORT+=("database: the settings are not saved in a file - they apply until the next restart")
		return 0
	fi
	step "Saved in $MYSQL_DROPIN (they apply after a restart too)"

	if [ "${#boot[@]}" -gt 0 ]; then
		echo "    These are read only when the database starts: ${boot[*]}"
		if ask_yn "    Restart the database now? (the sites here stop for a few seconds)" n; then
			if mysql_restart; then
				ok "The database was restarted with the new settings"
				for k in "${boot[@]}"; do jlog my "$k" "${LV[$k]:-}" "${RV[$k]:-}"; done
			else
				# the problem is in the settings read at startup: they are removed,
				# those accepted live stay; if it still does not start - everything is put back
				warn "The database did not start with ${boot[*]} - removing them and starting it again."
				mysql_dropin_rollback
				[ "${#live[@]}" -gt 0 ] && mysql_dropin_write "${live[@]}"
				if mysql_restart; then
					REPORT+=("database: did not start with ${boot[*]} - these were NOT applied, the others are in effect")
				else
					mysql_dropin_rollback
					if mysql_restart; then
						REPORT+=("database: did not start with the new settings - put everything back as it was")
					else
						REPORT+=("THE DATABASE DOES NOT START - check at once: systemctl status mariadb / mysql")
					fi
				fi
			fi
		else
			REPORT+=("database: ${boot[*]} will take effect at the next restart of the database")
			for k in "${boot[@]}"; do jlog my "$k" "${LV[$k]:-}" "${RV[$k]:-}"; done
		fi
	fi
}

# a_mysql compat|sizing|extra
a_mysql() {
	local which="$1" k i
	local -a keys=() all=()
	d_mysql
	case "$which" in
		compat) keys=(${D_MYC[@]+"${D_MYC[@]}"}) ;;
		sizing) keys=(${D_MYS[@]+"${D_MYS[@]}"}) ;;
		*) keys=(${D_MYX[@]+"${D_MYX[@]}"}) ;;
	esac
	if [ "$which" = "extra" ] && [ "${#D_MYX_SKIP[@]}" -gt 0 ]; then
		echo "    Not carried over (paths, ports, replication and similar): ${D_MYX_SKIP[*]}"
	fi
	[ "${#keys[@]}" -gt 0 ] || return 0

	# the third group is anything from my.cnf on the old server -> chosen from a list
	if [ "$which" = "extra" ]; then
		all=("${keys[@]}")
		keys=()
		UI_TITLE="Other settings from my.cnf on $SRC_LABEL - here -> there"
		UI_HEAD=(
			"They are given explicitly in the database configuration on $SRC_LABEL, and have another value here."
			"Mark the ones to apply."
		)
		UI_COLHEAD=""
		UI_ITEMS=()
		for k in "${all[@]}"; do UI_ITEMS+=("$(printf '%-34s %s  ->  %s' "$k" "${LV[$k]:-}" "${RV[$k]:-}")"); done
		UI_CUR=0
		ui_list multi || return 0
		for i in "${!UI_MARK[@]}"; do [ "${UI_MARK[i]}" = 1 ] && keys+=("${all[i]}"); done
		ui_leave
		[ "${#keys[@]}" -gt 0 ] || return 0
	fi

	echo "    Database: here $(my_local 'SELECT VERSION()' 2> /dev/null), on $SRC_LABEL $(head -n1 "$PDIR/profile/db/mysql/version" 2> /dev/null)"
	if [ "$which" = "sizing" ]; then
		echo "    RAM: here $(human "$(($(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2> /dev/null || echo 0) * 1024))"), on $SRC_LABEL $(human "$((${PM[MEM_KB]:-0} * 1024))") - these values should fit the memory HERE."
	fi
	printf '        %-34s %s\n' "SETTING" "HERE  ->  ON $SRC_LABEL"
	for k in "${keys[@]}"; do printf '        %-34s %s  ->  %s\n' "$k" "${LV[$k]:-}" "${RV[$k]:-}"; done
	ask_yn "    Apply these ${#keys[@]} settings?" n || return 0
	mysql_apply "${keys[@]}"
}

# --- other apt packages ------------------------------------------------------------------------
d_other_pkgs() {
	local p
	local -A have=()
	D_OPKG=()
	[ -s "$PDIR/profile/apt/manual" ] || return 0
	command -v dpkg-query > /dev/null 2>&1 || return 0
	while read -r p; do
		[ -n "$p" ] && have[$p]=1
	done < <(dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\n' 2> /dev/null | awk -F'\t' '$1 ~ /^ii/ {sub(/:.*/, "", $2); print $2}')
	while read -r p; do
		[[ "$p" =~ ^[a-z0-9][a-z0-9.+-]+$ ]] || continue
		# the kernel, boot, libraries and Hestia itself are not carried over this way
		[[ "$p" =~ ^(php|linux-|grub|lib|hestia|shim|initramfs|firmware|cloud-|ubuntu-|systemd|base-|dpkg|apt) ]] && continue
		# the services Hestia installs and manages itself (another version of the database
		# or of the web server must not come in from here)
		[[ "$p" =~ ^(mariadb|mysql|postgresql|nginx|apache2|exim4|dovecot|bind9|clamav|spamassassin|spamd|proftpd|vsftpd|roundcube|phpmyadmin|phppgadmin|awstats|fail2ban) ]] && continue
		[ -n "${have[$p]:-}" ] || D_OPKG+=("$p")
	done < "$PDIR/profile/apt/manual"
	return 0
}
a_other_pkgs() {
	local i p
	local -a pick=() avail=() missing=()
	d_other_pkgs
	[ "${#D_OPKG[@]}" -gt 0 ] || return 0
	UI_TITLE="Packages installed by hand on $SRC_LABEL that are not here"
	UI_HEAD=("Mark only those the sites use (e.g. redis-server, memcached, imagemagick).")
	UI_COLHEAD=""
	UI_ITEMS=("${D_OPKG[@]}")
	UI_CUR=0
	ui_list multi || return 0
	for i in "${!UI_MARK[@]}"; do [ "${UI_MARK[i]}" = 1 ] && pick+=("${D_OPKG[i]}"); done
	ui_leave
	[ "${#pick[@]}" -gt 0 ] || return 0
	for p in "${pick[@]}"; do
		if apt_available "$p"; then avail+=("$p"); else missing+=("$p"); fi
	done
	[ "${#missing[@]}" -gt 0 ] && REPORT+=("packages apt cannot find here: ${missing[*]}")
	[ "${#avail[@]}" -gt 0 ] || return 0
	echo "    To install: ${avail[*]}"
	ask_yn "    Install them with apt?" y || return 0
	if apt_install "${avail[@]}"; then
		ok "Installed: ${avail[*]}"
		jlog apt "${avail[*]}"
	else
		REPORT+=("apt returned an error when installing: ${avail[*]}")
	fi
}

# --- global settings ---------------------------------------------------------------------------
# Removes the values of passwords and keys from a configuration file (stdin -> stdout).
# Applies to commented-out lines too - an old password is often left there.
# The same function is in hestia-export.sh - so the local file and the one from the
# profile are compared in the same way.
redact() {
	sed -E \
		-e 's/^([[:space:]]*([#;]+[[:space:]]*)?(requirepass|masterauth|masteruser)[[:space:]]+).+$/\1<removed>/I' \
		-e 's/^([[:space:]]*([#;]+[[:space:]]*)?[A-Za-z0-9_.-]*(password|passwd|pass|secret|api_?key|token)[A-Za-z0-9_.-]*[[:space:]]*[=:][[:space:]]*).+$/\1<removed>/I' \
		-e 's/((--?|[?&])(password|passwd|pass|secret|api_?key|token)[= ])[^[:space:]&]+/\1<removed>/Ig' \
		-e 's#(://[^/:@[:space:]]+:)[^@/[:space:]]+@#\1<removed>@#g'
}

# Apache: enabled modules (a missing module = error 500 with an .htaccess that uses it)
d_apache_mods() {
	local m
	local -A have=()
	D_AMOD=() D_AMOD_NA=()
	[ -s "$PDIR/profile/global/apache-mods" ] || return 0
	command -v a2query > /dev/null 2>&1 || return 0          # there is no Apache here
	while read -r m; do
		[ -n "$m" ] && have[$m]=1
	done < <(a2query -m 2> /dev/null | awk '{print $1}')
	[ "${#have[@]}" -gt 0 ] || return 0
	while read -r m; do
		[[ "$m" =~ ^[a-z0-9_]+$ ]] || continue
		[ -n "${have[$m]:-}" ] && continue
		# the way Apache itself runs is not carried over like this
		[[ "$m" =~ ^(mpm_|php|ruid2|suexec) ]] && continue
		if [ -e "$APACHE_ETC/mods-available/$m.load" ]; then D_AMOD+=("$m"); else D_AMOD_NA+=("$m"); fi
	done < "$PDIR/profile/global/apache-mods"
	return 0
}
a_apache_mods() {
	local m
	d_apache_mods
	[ "${#D_AMOD[@]}" -gt 0 ] || return 0
	echo "    Enabled on $SRC_LABEL, disabled here: ${D_AMOD[*]}"
	ask_yn "    Enable them (a2enmod)?" y || return 0
	a2enmod -q "${D_AMOD[@]}" > /dev/null 2>&1
	if apache2ctl configtest > /dev/null 2>&1; then
		systemctl restart apache2 > /dev/null 2>&1
		ok "Enabled: ${D_AMOD[*]}"
		for m in "${D_AMOD[@]}"; do jlog amod "$m"; done
	else
		a2dismod -q "${D_AMOD[@]}" > /dev/null 2>&1
		warn "Apache does not accept the configuration with these modules - disabled them again."
		REPORT+=("the Apache modules ${D_AMOD[*]} were not enabled (apache2ctl configtest gives an error)")
	fi
}

# Panel settings (hestia.conf) - only the harmless keys
d_hconf() {
	local line k rv lv
	D_HCONF=()
	[ -s "$PDIR/profile/global/hestia.conf" ] || return 0
	while IFS= read -r line; do
		[[ "$line" =~ ^([A-Z0-9_]+)=\'(.*)\'$ ]] || continue
		k="${BASH_REMATCH[1]}"
		rv="${BASH_REMATCH[2]}"
		[[ "$k=" =~ $HCONF_KEYS ]] || continue
		[[ "$rv" =~ ^[A-Za-z0-9\ _.,:@/+-]*$ ]] || continue
		grep -q "^$k='" "$L_HESTIA/conf/hestia.conf" 2> /dev/null || continue      # this version of Hestia has no such key
		lv=$(conf_get "$L_HESTIA/conf/hestia.conf" "$k")
		[ "$lv" != "$rv" ] && D_HCONF+=("$k|$lv|$rv")
	done < "$PDIR/profile/global/hestia.conf"
	return 0
}
a_hconf() {
	local i item k lv rv
	local -a pick=()
	d_hconf
	[ "${#D_HCONF[@]}" -gt 0 ] || return 0
	UI_TITLE="Panel settings - here -> on $SRC_LABEL"
	UI_HEAD=("Mark the ones that should become as on $SRC_LABEL.")
	UI_COLHEAD=""
	UI_ITEMS=()
	for item in "${D_HCONF[@]}"; do
		IFS='|' read -r k lv rv <<< "$item"
		UI_ITEMS+=("$(printf '%-34s %s  ->  %s' "$k" "${lv:-(empty)}" "${rv:-(empty)}")")
	done
	UI_CUR=0
	ui_list multi || return 0
	for i in "${!UI_MARK[@]}"; do [ "${UI_MARK[i]}" = 1 ] && pick+=("${D_HCONF[i]}"); done
	ui_leave
	for item in ${pick[@]+"${pick[@]}"}; do
		IFS='|' read -r k lv rv <<< "$item"
		if hconf_set "$k" "$rv"; then
			ok "$k = $rv"
			jlog hconf "$k" "$lv" "$rv"
		else
			REPORT+=("the panel setting $k was not applied (the Hestia command returned an error)")
		fi
	done
}

# Hestia firewall: rules the old server has and this one does not.
# A rule can point to an address list (ipset - e.g. the Cloudflare addresses);
# if the list is not here, it is created from the same source.
d_firewall() {
	local ref="$PDIR/profile/global/firewall-rules.conf" refset="$PDIR/profile/global/firewall-ipset.conf"
	local loc="$L_HESTIA/data/firewall/rules.conf" locset="$L_HESTIA/data/firewall/ipset.conf"
	local line a p port ip c name src ver auto only="" n_only=0 key
	local -A have=() inref=() lset=() rset=() addset=()
	D_FW=() D_FW_SKIP=() D_FW_IPSET=()
	[ -s "$ref" ] && [ -f "$loc" ] && [ -x "$L_HESTIA/bin/v-add-firewall-rule" ] || return 0
	while IFS= read -r line; do
		have["$(kv ACTION "$line")|$(kv PROTOCOL "$line")|$(kv PORT "$line")|$(kv IP "$line")"]=1
	done < "$loc"
	if [ -f "$locset" ]; then
		while IFS= read -r line; do
			name=$(kv LISTNAME "$line")
			[ -n "$name" ] && lset[$name]=1
		done < "$locset"
	fi
	if [ -f "$refset" ]; then
		while IFS= read -r line; do
			name=$(kv LISTNAME "$line")
			[[ "$name" =~ ^[A-Za-z0-9_-]+$ ]] && rset[$name]="$(kv SOURCE "$line")|$(kv IP_VERSION "$line")|$(kv AUTOUPDATE "$line")"
		done < "$refset"
	fi
	while IFS= read -r line; do
		[ "$(kv SUSPENDED "$line")" = "yes" ] && continue
		a=$(kv ACTION "$line")
		p=$(kv PROTOCOL "$line")
		port=$(kv PORT "$line")
		ip=$(kv IP "$line")
		c=$(kv COMMENT "$line")
		inref["$a|$p|$port|$ip"]=1
		[[ "$a" =~ ^(ACCEPT|DROP)$ ]] && [[ "$p" =~ ^(TCP|UDP|ICMP)$ ]] && [[ "$port" =~ ^[0-9,:-]+$ ]] || continue
		[ -n "${have["$a|$p|$port|$ip"]:-}" ] && continue
		c="${c//[^A-Za-z0-9._-]/_}"
		[[ "$c" =~ ^[A-Za-z0-9].*[A-Za-z0-9]$ ]] || c=""
		if [[ "$ip" =~ ^ipset:([A-Za-z0-9_-]+)$ ]]; then
			name="${BASH_REMATCH[1]}"
			if [ -z "${lset[$name]:-}" ]; then
				IFS='|' read -r src ver auto <<< "${rset[$name]:-}"
				# the source must be an internet address or a script/file that exists here too
				if [ -x "$L_HESTIA/bin/v-add-firewall-ipset" ] && fw_source_ok "$src"; then
					[ -z "${addset[$name]:-}" ] && D_FW_IPSET+=("$name|$src|${ver:-v4}|${auto:-yes}")
					addset[$name]=1
				else
					D_FW_SKIP+=("firewall: $a $p $port from the list '$name' - the list is not here and cannot be created automatically")
					continue
				fi
			fi
			D_FW+=("$a|$ip|$port|$p|$c")
		elif ! [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]]; then
			D_FW_SKIP+=("firewall: $a $p $port from '$ip' - add it by hand")
		elif [ "$a" = "DROP" ] && [ "$ip" = "0.0.0.0/0" ]; then
			# a ban for everyone could cut off access to THIS server (e.g. another SSH port)
			D_FW_SKIP+=("firewall: DROP for everyone on $p $port - not adding it automatically")
		else
			D_FW+=("$a|$ip|$port|$p|$c")
		fi
	done < "$ref"
	# Rules that exist only here. If on the old server the web ports are open
	# only for Cloudflare, and here - for everyone, the difference shows right here.
	while IFS= read -r line; do
		[ "$(kv SUSPENDED "$line")" = "yes" ] && continue
		key="$(kv ACTION "$line")|$(kv PROTOCOL "$line")|$(kv PORT "$line")|$(kv IP "$line")"
		[ -n "${inref[$key]:-}" ] && continue
		n_only=$((n_only + 1))
		[ "$n_only" -le 6 ] && only+="$(kv ACTION "$line") $(kv PROTOCOL "$line") $(kv PORT "$line") from $(kv IP "$line"); "
	done < "$loc"
	[ "$n_only" -gt 6 ] && only+="... and $((n_only - 6)) more; "
	[ -n "$only" ] && D_FW_SKIP+=("firewall: there are rules here that $SRC_LABEL does not have (I leave them alone; remove them in the panel if they are not needed) - ${only%; }")
	return 0
}
# source of an address list: an internet address or a script/file that exists here too
fw_source_ok() {
	local src="$1"
	if [[ "$src" =~ ^https?://[A-Za-z0-9._~:/?#@!=+,%-]+$ ]]; then return 0; fi
	if [[ "$src" =~ ^script:(/[A-Za-z0-9._/-]+)$ ]] && [ -x "${BASH_REMATCH[1]}" ]; then return 0; fi
	if [[ "$src" =~ ^file:(/[A-Za-z0-9._/-]+)$ ]] && [ -f "${BASH_REMATCH[1]}" ]; then return 0; fi
	return 1
}
a_firewall() {
	local item a ip port p c name src ver auto n_set=0 n_rule=0
	local -A failed=()
	d_firewall
	[ $((${#D_FW[@]} + ${#D_FW_IPSET[@]})) -gt 0 ] || return 0
	for item in ${D_FW_IPSET[@]+"${D_FW_IPSET[@]}"}; do
		IFS='|' read -r name src ver auto <<< "$item"
		echo "    New address list: $name  (source: $src)"
	done
	[ "${#D_FW[@]}" -gt 0 ] && echo "    Rules from $SRC_LABEL that are not here:"
	for item in ${D_FW[@]+"${D_FW[@]}"}; do
		IFS='|' read -r a ip port p c <<< "$item"
		printf '        %-7s %-4s port %-14s from %-22s %s\n' "$a" "$p" "$port" "$ip" "$c"
	done
	ask_yn "    Add them?" n || return 0
	for item in ${D_FW_IPSET[@]+"${D_FW_IPSET[@]}"}; do
		IFS='|' read -r name src ver auto <<< "$item"
		if "$L_HESTIA/bin/v-add-firewall-ipset" "$name" "$src" "$ver" "$auto" > /dev/null 2>&1; then
			jlog ipset "$name"
			n_set=$((n_set + 1))
		else
			failed[$name]=1
			REPORT+=("firewall: the list '$name' was not created (v-add-firewall-ipset returned an error)")
		fi
	done
	for item in ${D_FW[@]+"${D_FW[@]}"}; do
		IFS='|' read -r a ip port p c <<< "$item"
		[ -n "${failed[${ip#ipset:}]:-}" ] && continue
		if "$L_HESTIA/bin/v-add-firewall-rule" "$a" "$ip" "$port" "$p" "$c" > /dev/null 2>&1; then
			jlog fw "$a" "$ip" "$port" "$p"
			n_rule=$((n_rule + 1))
		else
			REPORT+=("firewall: the rule $a $p $port from $ip was not added")
		fi
	done
	ok "Added: lists $n_set of ${#D_FW_IPSET[@]}, rules $n_rule of ${#D_FW[@]}"
}

# Time zone
d_tz() {
	local ref="${PM[TIMEZONE]:-}" loc
	D_TZ="" D_TZ_LOC=""
	[[ "$ref" =~ ^[A-Za-z0-9_+/-]+$ ]] || return 0
	loc=$(timedatectl show -p Timezone --value 2> /dev/null || cat /etc/timezone 2> /dev/null)
	if [ -n "$loc" ] && [ "$loc" != "$ref" ]; then
		D_TZ="$ref"
		D_TZ_LOC="$loc"
	fi
	return 0
}
a_tz() {
	d_tz
	[ -n "$D_TZ" ] || return 0
	echo "    Here: $D_TZ_LOC, on $SRC_LABEL: $D_TZ (affects cron jobs and the times in the database)"
	ask_yn "    Change it to $D_TZ?" y || return 0
	if "$L_HESTIA/bin/v-change-sys-timezone" "$D_TZ" > /dev/null 2>&1; then
		ok "The time zone is $D_TZ"
		jlog tz "$D_TZ_LOC" "$D_TZ"
	else
		REPORT+=("the time zone was not changed (v-change-sys-timezone returned an error)")
	fi
}

# Global service configurations - view only
d_gfiles() {
	local base="$PDIR/profile/global/files" f rel loc top
	D_GF=()
	[ -d "$base" ] || return 0
	while IFS= read -r f; do
		rel="${f#"$base"}"
		[[ "$rel" =~ ^/[A-Za-z0-9._/+@-]+$ ]] || continue
		[[ "$rel" == *..* ]] && continue
		loc="$SYS_ROOT$rel"
		if [ ! -e "$loc" ]; then
			# if the whole service is not here (e.g. Apache on an nginx-only server), it is not a difference
			top="${rel#/etc/}"
			if [[ "$top" == */* ]] && [ ! -d "$SYS_ROOT/etc/${top%%/*}" ]; then continue; fi
			D_GF+=("only|$rel")
		elif ! cmp -s <(redact < "$loc") "$f"; then
			D_GF+=("diff|$rel")
		fi
	done < <(find "$base" -type f | LC_ALL=C sort)
	return 0
}
page() { if command -v less > /dev/null 2>&1; then less -R; else cat; fi; }
a_gfiles() {
	local item st rel save i
	d_gfiles
	[ "${#D_GF[@]}" -gt 0 ] || return 0
	save="/root/hestia-profile-${PM[HOSTNAME]//[^A-Za-z0-9._-]/_}"
	i=0
	while true; do
		UI_TITLE="Global configurations - $DST_LABEL compared with $SRC_LABEL"
		UI_HEAD=(
			"View only: these files contain IP addresses and names of the server, and Hestia writes some of"
			"them itself - so they are not overwritten automatically. Enter shows the differences."
		)
		UI_COLHEAD=""
		UI_ITEMS=("Save the files from $SRC_LABEL in $save (for work by hand)")
		for item in "${D_GF[@]}"; do
			IFS='|' read -r st rel <<< "$item"
			if [ "$st" = "diff" ]; then UI_ITEMS+=("different    $rel"); else UI_ITEMS+=("not here     $rel"); fi
		done
		UI_CUR="$i"
		ui_list single || break
		i="$UI_CUR"
		ui_leave
		if [ "$i" -eq 0 ]; then
			if mkdir -p "$save" && cp -a "$PDIR/profile/." "$save/" && chmod -R go-rwx "$save"; then
				ok "Saved in $save (the global configurations are in $save/global/files)"
			else
				warn "Could not write to $save"
			fi
			read -r -p "Enter to go back... " item || exit 1
			continue
		fi
		IFS='|' read -r st rel <<< "${D_GF[$((i - 1))]}"
		trap '' INT          # Ctrl-C in the viewer must not stop the whole script
		if [ "$st" = "diff" ]; then
			diff -u --label "here: $rel" --label "$SRC_LABEL: $rel" \
				<(redact < "$SYS_ROOT$rel") "$PDIR/profile/global/files$rel" | page
		else
			page < "$PDIR/profile/global/files$rel"
		fi
		trap on_signal INT
	done
	ui_leave
}

# things that are only reported
global_notes() {
	local f u list=""
	local -A have=()
	GNOTES=()
	# database users outside Hestia
	if [ -s "$PDIR/profile/db/mysql/extra-users" ]; then
		while read -r u; do
			[ -n "$u" ] && have[$u]=1
		done < <(my_local "SELECT CONCAT(User,'@',Host) FROM mysql.user" 2> /dev/null)
		if [ "${#have[@]}" -gt 0 ]; then
			while read -r u; do
				[[ "$u" =~ ^[A-Za-z0-9._%@:-]+$ ]] || continue
				[ -n "${have[$u]:-}" ] || list+="$u "
			done < "$PDIR/profile/db/mysql/extra-users"
			[ -n "$list" ] && GNOTES+=("database users outside Hestia that are not here (create them by hand): ${list% }")
		fi
	fi
	# services with a password on the old server - the passwords are not in the profile
	list=""
	if [ -d "$PDIR/profile/global/files" ]; then
		while IFS= read -r f; do
			list+="${f#"$PDIR/profile/global/files"} "
		done < <(grep -rl '<removed>' "$PDIR/profile/global/files" 2> /dev/null | LC_ALL=C sort | head -n 8)
		[ -n "$list" ] && GNOTES+=("on $SRC_LABEL these files contain passwords - they are NOT in the profile; if the service is used here too, set them by hand: ${list% }")
	fi
	[ -s "$PDIR/profile/db/pgsql/settings" ] && command -v psql > /dev/null 2>&1 \
		&& GNOTES+=("PostgreSQL: the changed settings of $SRC_LABEL are in the profile (db/pgsql/settings) - they are not applied automatically")
	return 0
}

# --- check: loaded PHP modules here compared with the old server -------------------------------
# output of "php -m" -> one module per line, in lower case (the same function is in
# hestia-export.sh; lines with a colon are PHP warnings, not module names)
clean_modules() { grep -E '^[A-Za-z0-9_ .+-]+$' | tr '[:upper:]' '[:lower:]' | LC_ALL=C sort -u; }
php_module_gaps() {
	local v sapi bin ref miss
	GAPS=()
	[ -f "$PDIR/profile/php/versions" ] || return 0
	while read -r v; do
		[[ "$v" =~ ^[0-9]+\.[0-9]+$ ]] || continue
		for sapi in fpm cli; do
			ref="$PDIR/profile/php/$v/modules-$sapi"
			[ -s "$ref" ] || continue
			bin="php$v"
			[ "$sapi" = "fpm" ] && bin="php-fpm$v"
			if ! command -v "$bin" > /dev/null 2>&1; then
				[ "$sapi" = "fpm" ] && GAPS+=("PHP $v: not installed here")
				continue
			fi
			miss=$(LC_ALL=C comm -23 <(clean_modules < "$ref") <("$bin" -m 2> /dev/null < /dev/null | clean_modules) | tr '\n' ' ')
			[ -n "${miss// /}" ] && GAPS+=("PHP $v ($sapi): missing modules ${miss% }")
		done
	done < "$PDIR/profile/php/versions"
	return 0
}

sec_add() {
	SEC_IDS+=("$1")
	UI_ITEMS+=("$2")
	UI_PRESET+=("$3")
}

# Downloads the profile and compares it with this server (fills all D_* lists).
# Returns 1 if there is no profile - the message has already been shown.
profile_load() {
	local rc
	ui_leave
	echo
	ensure_conn || return 1
	info "Getting the profile of $SRC_LABEL ($PROFILE_NAME)"
	profile_fetch
	rc=$?
	if [ "$rc" -eq 2 ]; then
		cat << EOF
  In $SRC_BPATH on $SRC_LABEL there is no file $PROFILE_NAME.

  It is made on the OLD server (the one the accounts come from):
      ./hestia-export.sh
  The script collects the PHP extensions, php.ini, the database settings and the Hestia
  templates and saves the file next to the archives. Then choose this item again.
EOF
		return 1
	elif [ "$rc" -ne 0 ]; then
		warn "The file $PROFILE_NAME is damaged or was not made with hestia-export.sh - not using it."
		return 1
	fi
	OS_HERE=""
	[ -r /etc/os-release ] && OS_HERE="$(sed -n 's/^ID=//p' /etc/os-release | tr -d '"') $(sed -n 's/^VERSION_ID=//p' /etc/os-release | tr -d '"')"

	d_php_versions
	d_php_packages
	d_php_extra
	d_php_ini
	d_php_default
	d_templates
	d_hpkgs
	d_mysql
	d_other_pkgs
	d_apache_mods
	d_hconf
	d_firewall
	d_tz
	d_gfiles
	return 0
}

# Item "Report only": writes to a file everything the alignment would change.
profile_report() {
	local f
	profile_load || return 0
	php_module_gaps
	global_notes
	f="$REPORT_DIR/hestia-sync-report-$(date +%Y%m%d-%H%M%S).txt"
	if ! report_write "$OS_HERE" > "$f" 2> /dev/null; then
		warn "Cannot write the report to $f"
		return 0
	fi
	chmod 600 "$f"
	trap '' INT
	page < "$f"
	trap on_signal INT
	ok "The report is saved in $f - nothing was changed on the server."
	return 0
}

# The main function of the alignment. Returns 0 if there is something to show on the screen.
profile_sync() {
	local i id line
	local -a marks=() titles=()
	profile_load || return 0

	SEC_IDS=() UI_ITEMS=() UI_PRESET=() REPORT=()
	[ "${#D_VERS[@]}" -gt 0 ] && sec_add vers "PHP versions - missing here: ${D_VERS[*]}" 1
	[ "${#D_PKGS[@]}" -gt 0 ] && sec_add pkgs "PHP packages - missing: ${#D_PKGS[@]}" 1
	[ $((${#D_EXTRA[@]} + ${#D_SKIP[@]})) -gt 0 ] && sec_add extra "PHP extensions and .ini from outside apt - to copy: ${#D_EXTRA[@]}" 1
	if [ "${#D_INI[@]}" -gt 0 ]; then
		line=$(printf '%s\n' "${D_INI[@]%%|*}" | LC_ALL=C sort -u | tr '\n' ' ')
		sec_add ini "php.ini - differs for PHP ${line% }" 0
	fi
	[ -n "$D_DEF" ] && sec_add def "Default PHP - here $D_DEF_LOC, on $SRC_LABEL $D_DEF" 0
	[ "${#D_TPL[@]}" -gt 0 ] && sec_add tpl "Hestia templates - missing: ${#D_TPL[@]}" 1
	[ "${#D_HPKG[@]}" -gt 0 ] && sec_add hpkg "Hestia hosting packages - missing: ${D_HPKG[*]}" 1
	[ "${#D_MYC[@]}" -gt 0 ] && sec_add myc "Database: compatibility settings - differences: ${#D_MYC[@]}" 0
	[ "${#D_MYS[@]}" -gt 0 ] && sec_add mys "Database: performance settings - differences: ${#D_MYS[@]} (depend on RAM)" 0
	[ $((${#D_MYX[@]} + ${#D_MYX_SKIP[@]})) -gt 0 ] && sec_add myx "Database: other settings from my.cnf on $SRC_LABEL - differences: ${#D_MYX[@]} (you choose which)" 0
	[ "${#D_OPKG[@]}" -gt 0 ] && sec_add opkg "Other apt packages - not here: ${#D_OPKG[@]} (you choose which)" 0
	[ "${#D_AMOD[@]}" -gt 0 ] && sec_add amod "Apache modules - disabled here: ${D_AMOD[*]}" 1
	[ "${#D_HCONF[@]}" -gt 0 ] && sec_add hconf "Panel settings - differences: ${#D_HCONF[@]} (you choose which)" 0
	[ $((${#D_FW[@]} + ${#D_FW_IPSET[@]})) -gt 0 ] && sec_add fw "Firewall - rules that are not here: ${#D_FW[@]}" 0
	[ -n "$D_TZ" ] && sec_add tz "Time zone - here $D_TZ_LOC, on $SRC_LABEL $D_TZ" 0
	[ "${#D_GF[@]}" -gt 0 ] && sec_add gfiles "Global configurations (nginx, mail, redis...) - different: ${#D_GF[@]} (view only)" 0

	if [ "${#SEC_IDS[@]}" -gt 0 ]; then
		UI_TITLE="Aligning $DST_LABEL $WITH_SRC $SRC_LABEL"
		UI_HEAD=(
			"Profile: ${PM[HOSTNAME]:-?}, ${PM[DATE]:-?}, ${PM[OS_ID]:-?} ${PM[OS_VERSION]:-}   (here: ${OS_HERE:-?})"
			"What is marked is applied item by item - with details and a question before each change."
		)
		if [ -n "$OS_HERE" ] && [ "$OS_HERE" != "${PM[OS_ID]:-} ${PM[OS_VERSION]:-}" ]; then
			UI_HEAD+=("The operating system is different - some packages may not match 1:1.")
		fi
		UI_COLHEAD=""
		UI_CUR=0
		if ! ui_list multi; then
			UI_PRESET=()
			return 1
		fi
		ui_leave
		marks=("${UI_MARK[@]}")          # the nested menus overwrite UI_MARK/UI_ITEMS
		titles=("${UI_ITEMS[@]}")
		for i in "${!SEC_IDS[@]}"; do
			[ "${marks[i]}" = 1 ] || continue
			id="${SEC_IDS[$i]}"
			echo
			info "${titles[$i]%% - *}"
			case "$id" in
				vers) a_php_versions ;;
				pkgs) a_php_packages ;;
				extra) a_php_extra ;;
				ini) a_php_ini ;;
				def) a_php_default ;;
				tpl) a_templates ;;
				hpkg) a_hpkgs ;;
				myc) a_mysql compat ;;
				mys) a_mysql sizing ;;
				myx) a_mysql extra ;;
				opkg) a_other_pkgs ;;
				amod) a_apache_mods ;;
				hconf) a_hconf ;;
				fw) a_firewall ;;
				tz) a_tz ;;
				gfiles) a_gfiles ;;
			esac
		done
	else
		ok "There are no differences to apply."
	fi

	# what is left after everything
	d_php_extra
	d_mysql
	d_apache_mods
	d_firewall
	php_module_gaps
	global_notes
	echo
	printf '%sState compared with %s%s\n' "$C_B" "$SRC_LABEL" "$C_0"
	if [ "${#GAPS[@]}" -eq 0 ] && [ -s "$PDIR/profile/php/versions" ]; then
		ok "All PHP modules loaded on $SRC_LABEL are loaded here too."
	fi
	[ "${#D_AMOD_NA[@]}" -gt 0 ] \
		&& REPORT+=("Apache modules from $SRC_LABEL that are not installed here: ${D_AMOD_NA[*]}")
	for line in ${GAPS[@]+"${GAPS[@]}"} ${D_SKIP[@]+"${D_SKIP[@]}"} ${D_MYNOTE[@]+"${D_MYNOTE[@]}"} \
		${D_FW_SKIP[@]+"${D_FW_SKIP[@]}"} ${GNOTES[@]+"${GNOTES[@]}"} ${REPORT[@]+"${REPORT[@]}"}; do
		printf '  %s!%s %s\n' "$C_Y" "$C_0" "$line"
		log "sync: $line"
	done
	return 0
}

#------------------------------- Journal of changes ------------------------------
# Every change made by "Align" is recorded here, so that it can be undone.
# The fields are separated with the invisible character \x1f (not a tab - it merges empty fields).
JSEP=$'\x1f'
jlog() {
	local f line
	mkdir -p "$STATE_DIR" 2> /dev/null && chmod 700 "$STATE_DIR" 2> /dev/null
	line="$(date '+%F %T')"
	for f in "$@"; do line+="$JSEP${f//[$'\x1f\n\r']/ }"; done
	if ! (
		umask 077
		printf '%s\n' "$line" >> "$JOURNAL"
	) 2> /dev/null && [ "$JOURNAL_WARNED" = "no" ]; then
		JOURNAL_WARNED="yes"
		warn "Cannot write to the journal $JOURNAL - the changes from this run cannot be undone from here."
	fi
	return 0
}
# number of recorded changes that can be undone (packages and PHP versions are not undone automatically)
journal_count() {
	local n=0
	[ -s "$JOURNAL" ] && n=$(awk -F"$JSEP" '$2 != "apt" && $2 != "phpver"' "$JOURNAL" 2> /dev/null | grep -c .)
	echo "${n:-0}"
}

# RULE the number of a firewall rule by its content
fw_rule_id() {
	local line
	[ -f "$L_HESTIA/data/firewall/rules.conf" ] || return 1
	while IFS= read -r line; do
		if [ "$(kv ACTION "$line")" = "$1" ] && [ "$(kv IP "$line")" = "$2" ] \
			&& [ "$(kv PORT "$line")" = "$3" ] && [ "$(kv PROTOCOL "$line")" = "$4" ]; then
			kv RULE "$line"
			return 0
		fi
	done < "$L_HESTIA/data/firewall/rules.conf"
	return 1
}

# applies a panel setting with the command Hestia has for it
hconf_set() {
	local k="$1" v="$2"
	case "$k" in
		DB_PMA_ALIAS) "$L_HESTIA/bin/v-change-sys-db-alias" pma "$v" ;;
		DB_PGA_ALIAS) "$L_HESTIA/bin/v-change-sys-db-alias" pga "$v" ;;
		WEBMAIL_ALIAS) "$L_HESTIA/bin/v-change-sys-webmail" "$v" ;;
		*) "$L_HESTIA/bin/v-change-sys-config-value" "$k" "$v" ;;
	esac > /dev/null 2>&1
}

# Is a copied template or hosting package used by an account on this server.
# If so, deleting it would break the next rebuild of the domain by Hestia.
hestia_file_in_use() {
	local f="$1" name
	name="${f##*/}"
	name="${name%.*}"
	[[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
	case "$f" in
		"$L_HESTIA"/data/templates/dns/*)
			grep -qs "TPL='$name'" "$L_HESTIA"/data/users/*/dns.conf
			;;
		"$L_HESTIA"/data/templates/web/*)
			grep -qsE "(TPL|BACKEND|PROXY)='$name'" "$L_HESTIA"/data/users/*/web.conf
			;;
		"$L_HESTIA"/data/packages/*)
			grep -qs "^PACKAGE='$name'" "$L_HESTIA"/data/users/*/user.conf
			;;
		*) return 1 ;;
	esac
}

# Undoing changes made by "Align". Returns 0 if there is something to show.
undo_changes() {
	local i j ts kind a b c d val out id n=0 line v keep
	local -a lines=() e_no=() e_kind=() e_a=() e_b=() e_c=() e_d=() info_apt=() info_php=() amods=() amod_no=() mykeys=() myboot=()
	local -A fpm=() gone=() myprev=()
	ui_leave
	echo
	if [ ! -s "$JOURNAL" ]; then
		echo "  There are no recorded alignment changes on this server."
		return 0
	fi
	mapfile -t lines < "$JOURNAL"
	UI_ITEMS=() UI_PRESET=()
	for ((i = ${#lines[@]} - 1; i >= 0; i--)); do
		IFS="$JSEP" read -r ts kind a b c d <<< "${lines[i]}"
		keep=1
		case "$kind" in
			apt)
				info_apt+=("$a")
				continue
				;;
			phpver)
				info_php+=("$a")
				continue
				;;
			phpini) line="php.ini for PHP $c ($d) - puts back the copy from before the change" ;;
			my) line="database: $a - back to '${b}' (now '${c}')" ;;
			file)
				line="deletes the copied file $a"
				if hestia_file_in_use "$a"; then
					line="IN USE by an account here, keep it - $a"
					keep=0
				fi
				;;
			phpmod) line="disables the PHP module $b for PHP $a" ;;
			amod) line="disables the Apache module $a" ;;
			hconf) line="panel: $a - back to '${b}'" ;;
			fw) line="removes the rule $a $d port $c from $b" ;;
			ipset) line="removes the address list '$a' from the firewall" ;;
			tz) line="time zone - back to $a" ;;
			phpdefault) line="default PHP - back to $a (rebuilds the sites here)" ;;
			*) continue ;;
		esac
		e_no+=("$i")
		e_kind+=("$kind")
		e_a+=("$a")
		e_b+=("$b")
		e_c+=("$c")
		e_d+=("$d")
		UI_ITEMS+=("${ts:5:11}  $line")
		UI_PRESET+=("$keep")
	done
	if [ "${#UI_ITEMS[@]}" -eq 0 ]; then
		UI_PRESET=()
		echo "  There are no changes that can be undone automatically."
	else
		UI_TITLE="Undo alignment changes"
		UI_HEAD=("The newest are at the top. The marked ones will be undone; unmark those that should stay.")
		[ $((${#info_apt[@]} + ${#info_php[@]})) -gt 0 ] \
			&& UI_HEAD+=("Installed packages and PHP versions are not removed from here - they are listed at the end.")
		UI_COLHEAD=""
		UI_CUR=0
		ui_list multi || return 1
		ui_leave
		for i in "${!UI_MARK[@]}"; do [ "${UI_MARK[i]}" = 1 ] && n=$((n + 1)); done
		if [ "$n" -eq 0 ] || ! ask_yn "Undo the $n chosen changes?" n; then return 1; fi

		for i in "${!e_no[@]}"; do
			[ "${UI_MARK[i]}" = 1 ] || continue
			kind="${e_kind[i]}" a="${e_a[i]}" b="${e_b[i]}" c="${e_c[i]}" d="${e_d[i]}"
			out="ok"
			case "$kind" in
				phpini)
					if [ -f "$b" ] && cp -p "$b" "$a"; then
						[ -n "$c" ] && fpm[$c]=1
					else
						out="the copy $b is missing"
					fi
					;;
				my)
					if [[ "$b" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then val="$b"; else val="'$b'"; fi
					if ! [[ "$b" =~ ^[A-Za-z0-9_,.:+=\ -]*$ ]]; then
						out="unusual old value"
					elif v=$(my_local "SET GLOBAL $a = $val" 2>&1); then
						mykeys+=("$a")
					elif grep -qi 'read only' <<< "$v"; then
						mykeys+=("$a")
						myboot+=("$a")
					else
						out="the database refused: ${v##*: }"
					fi
					# is there an earlier alignment of the same setting that stays in effect -
					# then its value must stay saved for after a restart too
					if [ "$out" = "ok" ]; then
						myprev[$a]=""
						for ((j = i + 1; j < ${#e_no[@]}; j++)); do
							if [ "${e_kind[j]}" = "my" ] && [ "${e_a[j]}" = "$a" ] && [ "${UI_MARK[j]}" != 1 ]; then
								myprev[$a]="keep"
								break
							fi
						done
						[ "${myprev[$a]}" = "keep" ] && mysql_dropin_put "$a" "$b"
					fi
					;;
				file)
					if [[ "$a" == /* ]] && [[ "$a" != *..* ]] && [ -f "$a" ]; then
						rm -f -- "$a" || out="could not delete it"
					fi
					[ -n "$b" ] && fpm[$b]=1
					;;
				phpmod)
					phpdismod -v "$a" "$b" > /dev/null 2>&1
					fpm[$a]=1
					;;
				amod)
					amods+=("$a")
					amod_no+=("${e_no[i]}")
					continue          # applied all at once below
					;;
				hconf) hconf_set "$a" "$b" || out="the Hestia command returned an error" ;;
				fw)
					if id=$(fw_rule_id "$a" "$b" "$c" "$d") && [ -n "$id" ]; then
						"$L_HESTIA/bin/v-delete-firewall-rule" "$id" > /dev/null 2>&1 || out="v-delete-firewall-rule returned an error"
					else
						UI_ITEMS[i]+=" (was already gone)"
					fi
					;;
				ipset) "$L_HESTIA/bin/v-delete-firewall-ipset" "$a" > /dev/null 2>&1 || out="v-delete-firewall-ipset returned an error (is a rule still using it?)" ;;
				tz) "$L_HESTIA/bin/v-change-sys-timezone" "$a" > /dev/null 2>&1 || out="v-change-sys-timezone returned an error" ;;
				phpdefault) run_logged "$L_HESTIA/bin/v-change-sys-php" "$a" || out="v-change-sys-php returned an error" ;;
			esac
			line="${UI_ITEMS[i]#*  }"
			if [ "$out" = "ok" ]; then
				ok "$line"
				gone[${e_no[i]}]=1
			else
				warn "NOT undone - $line ($out)"
			fi
		done

		if [ "${#amods[@]}" -gt 0 ]; then
			a2dismod -q "${amods[@]}" > /dev/null 2>&1
			if apache2ctl configtest > /dev/null 2>&1; then
				systemctl restart apache2 > /dev/null 2>&1
				ok "disabled Apache modules: ${amods[*]}"
				for i in "${amod_no[@]}"; do gone[$i]=1; done
			else
				a2enmod -q "${amods[@]}" > /dev/null 2>&1
				warn "Apache does not accept the configuration without ${amods[*]} - leaving them enabled."
			fi
		fi
		if [ "${#mykeys[@]}" -gt 0 ]; then
			for v in "${mykeys[@]}"; do
				[ "${myprev[$v]:-}" = "keep" ] || mysql_dropin_remove "$v"
			done
			if [ "${#myboot[@]}" -gt 0 ]; then
				echo "    These are read only when the database starts: ${myboot[*]}"
				if ask_yn "    Restart the database now?" n; then
					if mysql_restart; then ok "The database was restarted"; else warn "The database did not start - check: systemctl status mariadb / mysql"; fi
				else
					echo "    They will go back at the next restart of the database."
				fi
			fi
		fi
		for v in "${!fpm[@]}"; do [ -n "$v" ] && restart_fpm "$v"; done

		# only the undone entries are removed from the journal
		(
			umask 077
			: > "$JOURNAL.new"
			for i in "${!lines[@]}"; do
				[ -n "${gone[$i]:-}" ] || printf '%s\n' "${lines[i]}" >> "$JOURNAL.new"
			done
		)
		mv -f "$JOURNAL.new" "$JOURNAL"
	fi

	if [ $((${#info_apt[@]} + ${#info_php[@]})) -gt 0 ]; then
		echo
		echo "  Not undone automatically (remove them by hand if needed):"
		[ "${#info_apt[@]}" -gt 0 ] && echo "      installed packages: ${info_apt[*]}   ->  apt remove NAME"
		[ "${#info_php[@]}" -gt 0 ] && echo "      installed PHP versions: ${info_php[*]}   ->  v-delete-web-php VERSION"
	fi
	return 0
}

#------------------------------- Report without changes --------------------------
rep_sec() { printf '\n== %s ==\n' "$1"; }

# Writes to stdout everything "Align" would change. Touches nothing.
report_write() {
	local os_here="$1" item kind v a b k p rel st lv rv none=""
	echo "Report: what aligning $DST_LABEL $WITH_SRC $SRC_LABEL would change"
	echo "Made at $(date '+%F %T'). NOTHING was changed on this server."
	echo "Profile: ${PM[HOSTNAME]:-?}, ${PM[DATE]:-?}, ${PM[OS_ID]:-?} ${PM[OS_VERSION]:-}   |   here: ${os_here:-?}"

	if [ "${#D_VERS[@]}" -gt 0 ]; then
		rep_sec "PHP versions missing here (installed with v-add-web-php)"
		printf '  %s\n' "${D_VERS[@]}"
	else none+="PHP versions; "; fi

	if [ "${#D_PKGS[@]}" -gt 0 ]; then
		rep_sec "PHP packages missing here (${#D_PKGS[@]})"
		for p in "${D_PKGS[@]}"; do
			if apt_available "$p"; then echo "  $p"; else echo "  $p   (apt cannot find it here)"; fi
		done
	else none+="PHP packages; "; fi

	if [ $((${#D_EXTRA[@]} + ${#D_SKIP[@]})) -gt 0 ]; then
		rep_sec "PHP extensions and .ini from outside apt"
		for item in ${D_EXTRA[@]+"${D_EXTRA[@]}"}; do
			IFS='|' read -r kind v a b <<< "$item"
			case "$kind" in
				so | abs) echo "  PHP $v: the extension $a is copied" ;;
				ini) echo "  PHP $v ($a): conf.d/$b is copied" ;;
				mod) echo "  PHP $v: the module $a is copied and enabled" ;;
			esac
		done
		for item in ${D_SKIP[@]+"${D_SKIP[@]}"}; do echo "  CANNOT be done automatically - $item"; done
	else none+="PHP extensions from outside apt; "; fi

	if [ "${#D_INI[@]}" -gt 0 ]; then
		rep_sec "php.ini - differences (here -> on $SRC_LABEL)"
		for item in "${D_INI[@]}"; do
			IFS='|' read -r v a <<< "$item"
			echo "  PHP $v ($a):"
			ini_diff "$PDIR/profile/php/$v/$a/php.ini" "$PHP_ETC/$v/$a/php.ini" 500
		done
	else none+="php.ini; "; fi

	[ -n "$D_DEF" ] && {
		rep_sec "Default PHP"
		echo "  here $D_DEF_LOC, on $SRC_LABEL $D_DEF"
	}

	if [ "${#D_TPL[@]}" -gt 0 ]; then
		rep_sec "Hestia templates missing here (${#D_TPL[@]})"
		printf '  %s\n' "${D_TPL[@]}"
	else none+="templates; "; fi

	[ "${#D_HPKG[@]}" -gt 0 ] && {
		rep_sec "Hestia hosting packages missing here"
		printf '  %s\n' "${D_HPKG[@]}"
	}

	if [ $((${#D_MYC[@]} + ${#D_MYS[@]} + ${#D_MYX[@]})) -gt 0 ]; then
		rep_sec "Database - settings with a different value (here -> on $SRC_LABEL)"
		[ "${#D_MYC[@]}" -gt 0 ] && echo "  For compatibility:"
		for k in ${D_MYC[@]+"${D_MYC[@]}"}; do printf '    %-34s %s  ->  %s\n' "$k" "${LV[$k]:-}" "${RV[$k]:-}"; done
		[ "${#D_MYS[@]}" -gt 0 ] && echo "  For performance (depend on RAM: here $(human "$(($(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2> /dev/null || echo 0) * 1024))"), there $(human "$((${PM[MEM_KB]:-0} * 1024))")):"
		for k in ${D_MYS[@]+"${D_MYS[@]}"}; do printf '    %-34s %s  ->  %s\n' "$k" "${LV[$k]:-}" "${RV[$k]:-}"; done
		[ "${#D_MYX[@]}" -gt 0 ] && echo "  Others, given explicitly in my.cnf on $SRC_LABEL:"
		for k in ${D_MYX[@]+"${D_MYX[@]}"}; do printf '    %-34s %s  ->  %s\n' "$k" "${LV[$k]:-}" "${RV[$k]:-}"; done
	else none+="database settings; "; fi
	[ "${#D_MYX_SKIP[@]}" -gt 0 ] && echo "  Not carried over (paths, ports, replication): ${D_MYX_SKIP[*]}"

	[ "${#D_OPKG[@]}" -gt 0 ] && {
		rep_sec "Other apt packages installed by hand on $SRC_LABEL that are not here"
		printf '  %s\n' "${D_OPKG[@]}"
	}

	if [ $((${#D_AMOD[@]} + ${#D_AMOD_NA[@]})) -gt 0 ]; then
		rep_sec "Apache modules"
		[ "${#D_AMOD[@]}" -gt 0 ] && echo "  will be enabled: ${D_AMOD[*]}"
		[ "${#D_AMOD_NA[@]}" -gt 0 ] && echo "  not installed here: ${D_AMOD_NA[*]}"
	fi

	[ "${#D_HCONF[@]}" -gt 0 ] && {
		rep_sec "Panel settings (here -> on $SRC_LABEL)"
		for item in "${D_HCONF[@]}"; do
			IFS='|' read -r k lv rv <<< "$item"
			printf '  %-34s %s  ->  %s\n' "$k" "${lv:-(empty)}" "${rv:-(empty)}"
		done
	}

	if [ $((${#D_FW[@]} + ${#D_FW_IPSET[@]} + ${#D_FW_SKIP[@]})) -gt 0 ]; then
		rep_sec "Firewall"
		for item in ${D_FW_IPSET[@]+"${D_FW_IPSET[@]}"}; do
			IFS='|' read -r a b k v <<< "$item"
			echo "  new address list: $a  (source: $b)"
		done
		for item in ${D_FW[@]+"${D_FW[@]}"}; do
			IFS='|' read -r a b k v p <<< "$item"
			printf '  new rule: %-7s %-4s port %-14s from %-22s %s\n' "$a" "$v" "$k" "$b" "$p"
		done
		for item in ${D_FW_SKIP[@]+"${D_FW_SKIP[@]}"}; do echo "  $item"; done
	fi

	[ -n "$D_TZ" ] && {
		rep_sec "Time zone"
		echo "  here $D_TZ_LOC, on $SRC_LABEL $D_TZ"
	}

	if [ "${#D_GF[@]}" -gt 0 ]; then
		rep_sec "Global configurations - for information only, not overwritten"
		for item in "${D_GF[@]}"; do
			IFS='|' read -r st rel <<< "$item"
			if [ "$st" = "diff" ]; then
				echo "  different: $rel"
				diff -u --label "here" --label "$SRC_LABEL" <(redact < "$SYS_ROOT$rel") "$PDIR/profile/global/files$rel" 2> /dev/null \
					| sed -n '3,62p' | sed 's/^/      /'
			else
				echo "  not here: $rel"
			fi
		done
	fi

	rep_sec "For information"
	for item in ${GAPS[@]+"${GAPS[@]}"} ${D_MYNOTE[@]+"${D_MYNOTE[@]}"} ${GNOTES[@]+"${GNOTES[@]}"}; do echo "  $item"; done
	[ -n "$none" ] && echo "  No differences: ${none%; }"
	return 0
}

#------------------------------- Cloudflare ---------------------------------------
# Replacing the address of the old server with the address of this one - in the DNS records in Cloudflare,
# through its API. The token is typed hidden (or comes from the variable
# CF_API_TOKEN / a file), is kept only in memory while the script runs, and
# goes neither to the log nor to the command line of curl.

is_ipv4() {
	local o
	[[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
	for o in "${BASH_REMATCH[@]:1}"; do [ "$((10#$o))" -le 255 ] || return 1; done
	return 0
}
# a private or reserved address - Cloudflare cannot reach it
is_private_ip() {
	[[ "$1" =~ ^(10\.|127\.|0\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]
}

# Gets the token: already typed -> environment variable -> file -> hidden question.
cf_token_get() {
	local t="" src="typed by hand"
	[ -n "$CF_TOKEN" ] && return 0
	if [ "$CF_ASK" = "no" ] && [ -n "$CF_TOKEN_ENV" ]; then
		t="$CF_TOKEN_ENV"
		src="from the CF_API_TOKEN variable"
	elif [ "$CF_ASK" = "no" ] && [ -n "$CF_TOKEN_FILE" ]; then
		[ -r "$CF_TOKEN_FILE" ] || {
			warn "Cannot read the token file: $CF_TOKEN_FILE"
			return 1
		}
		if [ -n "$(find "$CF_TOKEN_FILE" -maxdepth 0 -perm /077 2> /dev/null)" ]; then
			warn "The file $CF_TOKEN_FILE is readable by other users too - chmod 600 $CF_TOKEN_FILE"
		fi
		IFS= read -r t < "$CF_TOKEN_FILE" || true
		src="from the file $CF_TOKEN_FILE"
	else
		echo "  A Cloudflare API token is needed with Zone -> DNS -> Edit and Zone -> Zone -> Read for the zones"
		echo "  that will be moved (dash.cloudflare.com -> My Profile -> API Tokens -> Create Token)."
		echo "  For the check alone DNS -> Read is enough; with Zone Settings -> Read the SSL mode is shown too."
		echo "  It is not shown while you type and is not saved anywhere."
		IFS= read -rs -p "  API token: " t || exit 1
		echo
	fi
	t="${t//[[:space:]]/}"
	if ! [[ "$t" =~ ^[A-Za-z0-9._-]{20,}$ ]]; then
		warn "This does not look like a Cloudflare API token."
		CF_ASK="yes"          # next time it is asked for by hand, not taken from the variable or the file again
		return 1
	fi
	CF_TOKEN="$t"
	log "cloudflare: the token is $src"
	return 0
}

# cf_api METHOD PATH [BODY] - request to the Cloudflare API. The answer stays in
# $TMPD/cf.json. Returns 0 only with "success": true; otherwise fills CF_ERR.
# The token goes to curl through its standard input, not as an argument.
cf_api() {
	local method="$1" path="$2" body="${3:-}" try
	local -a args=()
	CF_ERR=""
	tmp_dir || return 1
	args=(-sS -X "$method" -o "$TMPD/cf.json" -w '%{http_code}' --connect-timeout 15 --max-time 60 -K -)
	[ -n "$body" ] && args+=(-H "Content-Type: application/json" --data "$body")
	for try in 1 2; do
		: > "$TMPD/cf.json"
		CF_HTTP=$(printf 'header = "Authorization: Bearer %s"\n' "$CF_TOKEN" \
			| curl "${args[@]}" "$CF_API$path" 2> "$TMPD/cf.err")
		# too many requests -> a short pause and one more try
		[ "$CF_HTTP" = "429" ] && [ "$try" -eq 1 ] || break
		sleep 20
	done
	if jq -e '.success == true' "$TMPD/cf.json" > /dev/null 2>&1; then return 0; fi
	CF_ERR=$(jq -r '[.errors[]?.message] | join("; ")' "$TMPD/cf.json" 2> /dev/null)
	[ -n "$CF_ERR" ] || CF_ERR=$(head -c 200 "$TMPD/cf.err" 2> /dev/null | tr -d '\r\n')
	[ -n "$CF_ERR" ] || CF_ERR="no answer"
	CF_ERR="HTTP ${CF_HTTP:-000}: $CF_ERR"
	return 1
}

# The zones the token can see -> CF_ZONE_ID[] / CF_ZONE_NAME[]
cf_load_zones() {
	local page=1 n id name st
	CF_ZONE_ID=() CF_ZONE_NAME=() CF_ZID=() CF_ZSTATUS=() CF_ZSSL=()
	CF_READY="no"
	[ -n "$TMPD" ] && rm -f "$TMPD"/cfz-*.tsv
	while [ "$page" -le 200 ]; do
		cf_api GET "/zones?per_page=50&page=$page" || return 1
		n=0
		while IFS=$'\t' read -r id name st; do
			[[ "$id" =~ ^[a-f0-9]{32}$ ]] && [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || continue
			CF_ZONE_ID+=("$id")
			CF_ZONE_NAME+=("$name")
			CF_ZID[${name,,}]="$id"
			CF_ZSTATUS[${name,,}]="${st:-active}"
			n=$((n + 1))
		done < <(jq -r '.result[]? | [.id, .name, (.status // "active")] | @tsv' "$TMPD/cf.json" 2> /dev/null)
		[ "$(jq -r '.result | length' "$TMPD/cf.json" 2> /dev/null)" = "50" ] || break
		page=$((page + 1))
	done
	return 0
}

# The A and TXT records of all zones -> CF_R_* (the content of TXT is in base64, so that
# it passes through the shell unchanged)
cf_load_records() {
	local i page zid id type name c64 proxied
	CF_R_ZONE=() CF_R_ID=() CF_R_TYPE=() CF_R_NAME=() CF_R_C64=() CF_R_PROX=()
	for i in "${!CF_ZONE_ID[@]}"; do
		zid="${CF_ZONE_ID[$i]}"
		page=1
		while [ "$page" -le 500 ]; do
			if ! cf_api GET "/zones/$zid/dns_records?per_page=500&page=$page"; then
				warn "Zone ${CF_ZONE_NAME[$i]}: cannot read the records ($CF_ERR) - skipping it."
				break
			fi
			while IFS="$JSEP" read -r id type name c64 proxied; do
				[[ "$id" =~ ^[a-f0-9]{32}$ ]] && [[ "$name" =~ ^[A-Za-z0-9._*-]+$ ]] && [ -n "$c64" ] || continue
				CF_R_ZONE+=("$i")
				CF_R_ID+=("$id")
				CF_R_TYPE+=("$type")
				CF_R_NAME+=("$name")
				CF_R_C64+=("$c64")
				CF_R_PROX+=("$proxied")
			done < <(jq -r '.result[]? | select(.type == "A" or .type == "TXT")
				| [.id, .type, .name, (.content | @base64), (.proxied // false | tostring)] | join("\u001f")' "$TMPD/cf.json" 2> /dev/null)
			[ "$(jq -r '.result | length' "$TMPD/cf.json" 2> /dev/null)" = "500" ] || break
			page=$((page + 1))
		done
		printf '\r    zones read: %s of %s ' "$((i + 1))" "${#CF_ZONE_ID[@]}"
	done
	echo
	return 0
}

# replaces an address in a text (SPF record) without touching longer addresses that contain it
cf_replace_ip() {
	local old="${2//./\\.}" e
	e="s/(^|[^0-9.])$old([^0-9.]|\$)/\\1$3\\2/g"
	printf '%s' "$1" | sed -E -e "$e" -e "$e"
}

# the domains of this server (sites with their aliases, mail and DNS domains) -> CF_LOCAL[]
cf_local_domains() {
	local f line d a ismail
	local -a names=()
	CF_LOCAL=() CF_LMAIL=()
	for f in "$L_HESTIA"/data/users/*/web.conf "$L_HESTIA"/data/users/*/mail.conf "$L_HESTIA"/data/users/*/dns.conf; do
		[ -f "$f" ] || continue
		ismail="no"
		[ "${f##*/}" = "mail.conf" ] && ismail="yes"
		while IFS= read -r line; do
			d=$(kv DOMAIN "$line")
			[[ "$d" =~ $RE_NAME ]] || continue
			CF_LOCAL[${d,,}]=1
			[ "$ismail" = "yes" ] && CF_LMAIL[${d,,}]=1
			a=$(kv ALIAS "$line")
			IFS=', ' read -ra names <<< "$a"
			for a in ${names[@]+"${names[@]}"}; do
				[[ "$a" =~ ^(\*\.)?[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && CF_LOCAL[${a,,}]=1
			done
		done < "$f"
	done
	return 0
}
# What a given name is to the domains of this server -> CF_KIND:
#   site = a site, alias, mail or DNS domain here
#   svc  = a service name of such a domain (www., mail., ftp. ...) or a record for all
#          its subdomains (*.)
#   mail = the name of a mail service (mail., smtp. ...) of a domain that has no mail here
#   sub  = another subdomain of it, for which there is no site here
#   none = the domain is not on this server
# Only site and svc are offered marked for the change.
cf_local_kind() {
	local n="${1,,}" base svc p
	CF_KIND="none"
	if [ -n "${CF_LOCAL[$n]:-}" ]; then
		CF_KIND="site"
		return 0
	fi
	[[ "$n" == *.* ]] || return 0
	base="${n#*.}"
	svc="${n%%.*}"
	if [ -n "${CF_LOCAL[$base]:-}" ] && [[ "$svc" =~ ^(\*|www|ftp)$ ]]; then
		CF_KIND="svc"
		return 0
	fi
	if [ -n "${CF_LOCAL[$base]:-}" ] && [[ "$svc" =~ ^(mail|webmail|smtp|imap|pop|pop3|mx|autodiscover|autoconfig)$ ]]; then
		# the mail names move only if the mail of the domain is on this server
		if [ -n "${CF_LMAIL[$base]:-}" ]; then CF_KIND="svc"; else CF_KIND="mail"; fi
		return 0
	fi
	p="$base"
	while [[ "$p" == *.* ]]; do
		if [ -n "${CF_LOCAL[$p]:-}" ]; then
			CF_KIND="sub"
			return 0
		fi
		p="${p#*.}"
	done
	return 0
}

# The new address: from the setting, from the Hestia addresses here or typed by hand -> CF_NEW.
# Returns 2 on cancel in the list, 1 on an invalid address.
cf_pick_new_ip() {
	local f ip nat x
	local -a cand=()
	local -A seen=()
	CF_NEW=""
	if [ -n "$CF_NEW_IP" ]; then
		CF_NEW="$CF_NEW_IP"
	else
		for f in "$L_HESTIA"/data/ips/*; do
			[ -f "$f" ] || continue
			ip="${f##*/}"
			nat=$(conf_get "$f" NAT)
			x="${nat:-$ip}"
			is_ipv4 "$x" && ! is_private_ip "$x" && [ -z "${seen[$x]:-}" ] || continue
			seen[$x]=1
			cand+=("$x")
		done
		if [ "${#cand[@]}" -eq 1 ]; then
			CF_NEW="${cand[0]}"
		elif [ "${#cand[@]}" -gt 1 ]; then
			UI_TITLE="Which address of $DST_LABEL should the records point to?"
			UI_HEAD=("The public addresses Hestia knows for this server.")
			UI_COLHEAD=""
			UI_ITEMS=("${cand[@]}" "Another one - I will type it")
			UI_CUR=0
			ui_list single || return 2
			ui_leave
			[ "$UI_CUR" -lt "${#cand[@]}" ] && CF_NEW="${cand[$UI_CUR]}"
		fi
		if [ -z "$CF_NEW" ]; then
			echo "  Hestia does not know a public address of this server (or you chose to type it)."
			read -r -p "  New address (of $DST_LABEL): " CF_NEW || exit 1
			CF_NEW="${CF_NEW//[[:space:]]/}"
		fi
	fi
	if ! is_ipv4 "$CF_NEW"; then
		warn "'$CF_NEW' is not an IPv4 address."
		return 1
	fi
	if is_private_ip "$CF_NEW"; then
		warn "$CF_NEW is a private address - Cloudflare cannot reach it. The public address of the server is needed."
		return 1
	fi
	return 0
}

# The old address: from the setting or chosen from the addresses the A records point to -> CF_OLD
cf_pick_old_ip() {
	local i c n ex line
	local -A cnt=() cntl=() sample=()
	local -a ips=()
	CF_OLD=""
	if [ -n "$CF_OLD_IP" ]; then
		CF_OLD="$CF_OLD_IP"
	else
		for i in "${!CF_R_ID[@]}"; do
			[ "${CF_R_TYPE[$i]}" = "A" ] || continue
			c=$(printf '%s' "${CF_R_C64[$i]}" | base64 -d 2> /dev/null)
			is_ipv4 "$c" || continue
			cnt[$c]=$((${cnt[$c]:-0} + 1))
			cntl[$c]="${cntl[$c]:-0}"
			cf_local_kind "${CF_R_NAME[$i]}"
			if [ "$CF_KIND" = "site" ] || [ "$CF_KIND" = "svc" ]; then cntl[$c]=$((cntl[$c] + 1)); fi
			[ "${cnt[$c]}" -le 3 ] && sample[$c]+="${sample[$c]:+, }${CF_R_NAME[$i]}"
		done
		[ -n "${cnt[$CF_NEW]:-}" ] && echo "  Already pointing to $CF_NEW: ${cnt[$CF_NEW]} records."
		while read -r n ex c; do
			[ -n "$c" ] && [ "$c" != "$CF_NEW" ] && ips+=("$c")
		done < <(for c in "${!cnt[@]}"; do printf '%s %s %s\n' "${cntl[$c]}" "${cnt[$c]}" "$c"; done | LC_ALL=C sort -k1,1rn -k2,2rn)
		if [ "${#ips[@]}" -eq 0 ]; then
			echo "  In the zones the token can see there are no A records to another address - there is nothing to change."
			return 1
		fi
		UI_TITLE="Which is the address of the old server ($SRC_LABEL)?"
		UI_HEAD=("The addresses the A records in Cloudflare point to now. The records with the chosen address will be"
			"offered for a change to $CF_NEW. At the top is the address with the most domains from $DST_LABEL."
			"A = all A records to the address;  HERE = how many of them belong to domains that are here.")
		UI_COLHEAD="IP                     A   HERE   "
		UI_ITEMS=()
		for c in "${ips[@]}"; do
			ex="${sample[$c]}"
			[ "${cnt[$c]}" -gt 3 ] && ex+=", ..."
			UI_ITEMS+=("$(printf '%-16s %7s %6s   %s' "$c" "${cnt[$c]}" "${cntl[$c]}" "$ex")")
		done
		UI_ITEMS+=("Another one - I will type it")
		UI_CUR=0
		ui_list single || return 2
		ui_leave
		if [ "$UI_CUR" -lt "${#ips[@]}" ]; then
			CF_OLD="${ips[$UI_CUR]}"
		else
			read -r -p "  Old address (of $SRC_LABEL): " line || exit 1
			CF_OLD="${line//[[:space:]]/}"
		fi
	fi
	if ! is_ipv4 "$CF_OLD"; then
		warn "'$CF_OLD' is not an IPv4 address."
		return 1
	fi
	if [ "$CF_OLD" = "$CF_NEW" ]; then
		warn "The old and the new address are the same ($CF_NEW)."
		return 1
	fi
	return 0
}

# preparation shared by the change and the undo: jq, curl, the address of the API, the token
cf_prepare() {
	ui_leave
	echo
	command -v jq > /dev/null 2>&1 || {
		warn "The jq command is missing (apt install jq)."
		return 1
	}
	if ! command -v curl > /dev/null 2>&1 || ! command -v base64 > /dev/null 2>&1; then
		warn "curl or base64 is missing on this server."
		return 1
	fi
	# the token must not travel over an unencrypted connection
	if ! [[ "$CF_API" =~ ^https://[A-Za-z0-9.-]+(/[A-Za-z0-9._/-]*)?$ ]] && ! [[ "$CF_API" =~ ^http://127\.0\.0\.1(:[0-9]+)?(/[A-Za-z0-9._/-]*)?$ ]]; then
		warn "CF_API must be an https address (now it is '$CF_API')."
		return 1
	fi
	tmp_dir || return 1
	cf_token_get || return 1
	return 0
}

# Menu item: replacing the old address with the new one in all zones the token can see
cf_switch() {
	local i c new n=0 n_prox=0 n_dir=0 n_txt=0 n_ok=0 body zi kind mark ufile shown=0 skipped=0
	local -a s_idx=() s_new=() pick=()
	cf_prepare || return 0

	info "Reading the zones from Cloudflare"
	if ! cf_load_zones; then
		warn "Cloudflare refused: $CF_ERR"
		CF_TOKEN=""          # with a wrong token it is asked for again next time, by hand
		CF_ASK="yes"
		return 0
	fi
	if [ "${#CF_ZONE_ID[@]}" -eq 0 ]; then
		warn "The token works but cannot see any zone - it also needs Zone -> Zone -> Read for the zones."
		CF_TOKEN=""
		CF_ASK="yes"
		return 0
	fi
	CF_READY="yes"
	ok "Zones: ${#CF_ZONE_ID[@]}"
	cf_load_records
	ok "A and TXT records: ${#CF_R_ID[@]}"

	cf_local_domains
	cf_pick_new_ip
	case $? in 0) ;; 2) return 1 ;; *) return 0 ;; esac
	cf_pick_old_ip
	case $? in 0) ;; 2) return 1 ;; *) return 0 ;; esac

	# the candidates: A records with the old address and TXT records (SPF) that contain it
	UI_ITEMS=() UI_PRESET=()
	for i in "${!CF_R_ID[@]}"; do
		c=$(printf '%s' "${CF_R_C64[$i]}" | base64 -d 2> /dev/null)
		if [ "${CF_R_TYPE[$i]}" = "A" ]; then
			[ "$c" = "$CF_OLD" ] || continue
			new="$CF_NEW"
			kind="A    DNS only"
			[ "${CF_R_PROX[$i]}" = "true" ] && kind="A    Proxied"
		else
			[[ "$c" != *$'\n'* ]] || continue
			new=$(cf_replace_ip "$c" "$CF_OLD" "$CF_NEW")
			[ "$new" != "$c" ] || continue
			kind="TXT  text"
			[[ "$c" == *v=spf1* ]] && kind="TXT  SPF"
		fi
		mark=1
		cf_local_kind "${CF_R_NAME[$i]}"
		case "$CF_KIND" in
			site | svc) UI_ITEMS+=("$(printf '%-14s %s' "$kind" "${CF_R_NAME[$i]}")") ;;
			mail)
				mark=0
				UI_ITEMS+=("$(printf '%-14s %s   %s' "$kind" "${CF_R_NAME[$i]}" "- the mail of the domain is not on $DST_LABEL")")
				;;
			sub)
				if [ "${CF_R_TYPE[$i]}" = "TXT" ]; then
					# a text record under a domain from this server (e.g. _spf.) - goes with the domain
					UI_ITEMS+=("$(printf '%-14s %s' "$kind" "${CF_R_NAME[$i]}")")
				else
					mark=0
					UI_ITEMS+=("$(printf '%-14s %s   %s' "$kind" "${CF_R_NAME[$i]}" "- subdomain of a domain from $DST_LABEL, but there is no such site here")")
				fi
				;;
			*)
				mark=0
				UI_ITEMS+=("$(printf '%-14s %s   %s' "$kind" "${CF_R_NAME[$i]}" "- the domain is not on $DST_LABEL")")
				;;
		esac
		UI_PRESET+=("$mark")
		s_idx+=("$i")
		s_new+=("$new")
	done
	if [ "${#s_idx[@]}" -eq 0 ]; then
		UI_PRESET=()
		echo "  There are no records pointing to $CF_OLD."
		return 0
	fi
	UI_TITLE="Records in Cloudflare to $CF_OLD - which should become $CF_NEW"
	UI_HEAD=(
		"The records of domains that exist on $DST_LABEL are marked; \"a\" marks all."
		"A record of a domain that has not been moved here will stop working if you change it."
		"Proxied = through Cloudflare (takes effect at once);  DNS only = direct (mail, FTP - depends on the TTL)."
	)
	UI_COLHEAD=""
	UI_CUR=0
	ui_list multi || return 1
	ui_leave
	for i in "${!UI_MARK[@]}"; do
		if [ "${UI_MARK[i]}" = 1 ]; then pick+=("$i"); else skipped=$((skipped + 1)); fi
	done
	if [ "${#pick[@]}" -eq 0 ]; then
		echo
		echo "  No records are marked - nothing was changed in Cloudflare."
		return 0
	fi

	echo
	printf '%sChange in Cloudflare: %s -> %s%s\n' "$C_B" "$CF_OLD" "$CF_NEW" "$C_0"
	for i in "${pick[@]}"; do
		n=$((n + 1))
		case "${CF_R_TYPE[${s_idx[$i]}]}" in
			A) if [ "${CF_R_PROX[${s_idx[$i]}]}" = "true" ]; then n_prox=$((n_prox + 1)); else n_dir=$((n_dir + 1)); fi ;;
			*) n_txt=$((n_txt + 1)) ;;
		esac
		shown=$((shown + 1))
		[ "$shown" -le 25 ] && printf '  %-7s %s\n' "${CF_R_TYPE[${s_idx[$i]}]}" "${CF_R_NAME[${s_idx[$i]}]}"
		log "cloudflare plan: ${CF_R_TYPE[${s_idx[$i]}]} ${CF_R_NAME[${s_idx[$i]}]} $CF_OLD -> $CF_NEW"
	done
	[ "$shown" -gt 25 ] && echo "  ... and $((shown - 25)) more (the full list is in the log)"
	echo
	echo "  A records through Cloudflare: $n_prox - they change at once for all visitors."
	echo "  Direct A records (grey cloud - mail, FTP etc.): $n_dir - take effect after the TTL runs out."
	echo "  TXT records that mention the address (SPF and similar): $n_txt"
	[ "$skipped" -gt 0 ] && echo "  Not marked - they stay on $CF_OLD: $skipped"
	echo "  Before this, run \"Check the sites here\" - after the change the visitors come to this server."
	echo "  The change can be undone from the same menu."
	# the only place a change in Cloudflare starts from: an explicit "yes";
	# the default is "no" and there is no setting or parameter that skips it
	if ! ask_yn "Change these $n records in Cloudflare?" n; then
		echo "  Declined - nothing was changed in Cloudflare."
		log "cloudflare: the change $CF_OLD -> $CF_NEW was declined ($n records)"
		return 0
	fi

	mkdir -p "$STATE_DIR" 2> /dev/null && chmod 700 "$STATE_DIR" 2> /dev/null
	ufile="$STATE_DIR/cloudflare-$(date +%Y%m%d-%H%M%S).log"
	(
		umask 077
		: > "$ufile"
	) 2> /dev/null || {
		warn "Cannot write $ufile - without it the change could not be undone from here. Nothing was changed."
		return 0
	}
	for i in "${pick[@]}"; do
		c="${s_idx[$i]}"
		zi="${CF_R_ZONE[$c]}"
		body=$(jq -cn --arg c "${s_new[$i]}" '{content: $c}')
		if cf_api PATCH "/zones/${CF_ZONE_ID[$zi]}/dns_records/${CF_R_ID[$c]}" "$body"; then
			n_ok=$((n_ok + 1))
			printf '%s\n' "${CF_ZONE_ID[$zi]}$JSEP${CF_R_ID[$c]}$JSEP${CF_R_TYPE[$c]}$JSEP${CF_R_NAME[$c]}$JSEP${CF_R_C64[$c]}$JSEP$(printf '%s' "${s_new[$i]}" | base64 -w0)" >> "$ufile"
			log "cloudflare: changed ${CF_R_TYPE[$c]} ${CF_R_NAME[$c]}"
			[ $((n_ok % 20)) -eq 0 ] && echo "    changed: $n_ok of $n"
		else
			warn "${CF_R_TYPE[$c]} ${CF_R_NAME[$c]}: $CF_ERR"
			if [[ "$CF_HTTP" =~ ^(401|403)$ ]]; then
				warn "The token is not allowed to change DNS records (Zone -> DNS -> Edit) - stopping here."
				echo "      At the next attempt I will ask for the token again."
				CF_TOKEN=""
				CF_ASK="yes"
				CF_READY="no"
				break
			fi
		fi
	done
	[ -s "$ufile" ] || rm -f "$ufile"
	[ -n "$TMPD" ] && rm -f "$TMPD"/cfz-*.tsv          # what was read for the report is no longer true
	if [ "$n_ok" -eq "$n" ]; then
		ok "$n_ok records were changed: $CF_OLD -> $CF_NEW"
	else
		warn "$n_ok of $n records were changed - see the messages above."
	fi
	echo "  Next: \"Report on DNS, Cloudflare and SSL\" - to see that the traffic now arrives here."
	return 0
}

# the newest file with a change in Cloudflare that can be undone
cf_last_file() {
	local f last=""
	for f in "$STATE_DIR"/cloudflare-*.log; do
		[ -s "$f" ] && last="$f"
	done
	[ -n "$last" ] && printf '%s' "$last"
}

# Menu item: undoes the last change - the records get their old content again
cf_undo() {
	local f ln zid rid type name old64 new64 old new cur n=0 n_ok=0 n_skip=0 n_fail=0 body shown=0
	local -a lines=() left=()
	f=$(cf_last_file)
	ui_leave
	echo
	if [ -z "$f" ]; then
		echo "  There is no recorded change in Cloudflare from this server."
		return 0
	fi
	mapfile -t lines < "$f"
	name="${f##*/cloudflare-}"
	echo "  The last change is from ${name%.log} - ${#lines[@]} records:"
	for ln in "${lines[@]}"; do
		IFS="$JSEP" read -r zid rid type name old64 new64 <<< "$ln"
		shown=$((shown + 1))
		[ "$shown" -le 25 ] && printf '      %-5s %s\n' "$type" "$name"
	done
	[ "$shown" -gt 25 ] && echo "      ... and $((shown - 25)) more"
	echo "  Each of them will get back its content from before the change. A record that"
	echo "  was changed by hand in the meantime is left alone."
	if ! ask_yn "Undo these ${#lines[@]} records in Cloudflare?" n; then
		echo "  Declined - nothing was changed in Cloudflare."
		return 0
	fi
	cf_prepare || return 0
	for ln in "${lines[@]}"; do
		IFS="$JSEP" read -r zid rid type name old64 new64 <<< "$ln"
		n=$((n + 1))
		if ! [[ "$zid" =~ ^[a-f0-9]{32}$ ]] || ! [[ "$rid" =~ ^[a-f0-9]{32}$ ]]; then
			n_fail=$((n_fail + 1))
			left+=("$ln")
			continue
		fi
		if ! cf_api GET "/zones/$zid/dns_records/$rid"; then
			warn "$type $name: $CF_ERR"
			if [ "$n" -eq 1 ] && [[ "$CF_HTTP" =~ ^(000|401|403)$ ]]; then
				CF_TOKEN=""
				CF_ASK="yes"
				warn "Stopping - check the token and try again. Nothing was changed."
				return 0
			fi
			n_fail=$((n_fail + 1))
			left+=("$ln")
			continue
		fi
		# compared without the quotes Cloudflare may put around a TXT record
		cur=$(jq -r '.result.content // ""' "$TMPD/cf.json" 2> /dev/null)
		new=$(printf '%s' "$new64" | base64 -d 2> /dev/null)
		old=$(printf '%s' "$old64" | base64 -d 2> /dev/null)
		if [ -z "$old" ] || [ "${cur//\"/}" != "${new//\"/}" ]; then
			n_skip=$((n_skip + 1))
			printf '      %s- %s %s was changed in the meantime - leaving it alone%s\n' "$C_D" "$type" "$name" "$C_0"
			continue
		fi
		body=$(jq -cn --arg c "$old" '{content: $c}')
		if cf_api PATCH "/zones/$zid/dns_records/$rid" "$body"; then
			n_ok=$((n_ok + 1))
			log "cloudflare: reverted $type $name"
		else
			n_fail=$((n_fail + 1))
			left+=("$ln")
			warn "$type $name: $CF_ERR"
		fi
	done
	[ -n "$TMPD" ] && rm -f "$TMPD"/cfz-*.tsv
	# only the records not undone because of an error stay in the file
	if [ "${#left[@]}" -gt 0 ]; then
		(
			umask 077
			printf '%s\n' "${left[@]}" > "$f.new"
		) && mv -f "$f.new" "$f"
	else
		rm -f "$f"
	fi
	if [ "$n_fail" -eq 0 ]; then
		ok "Undone: $n_ok, skipped (changed by hand): $n_skip"
	else
		warn "Undone: $n_ok, skipped: $n_skip, with an error: $n_fail - you can try again."
	fi
	return 0
}

# Cloudflare submenu
menu_cloudflare() {
	local f when
	while true; do
		f=$(cf_last_file)
		when="${f##*/cloudflare-}"
		UI_TITLE="Cloudflare - change the server address in the DNS records"
		UI_HEAD=(
			"Replaces the address of $SRC_LABEL with the address of $DST_LABEL in all zones the token can see."
			"Needs an API token; before every change it shows exactly which records will change."
		)
		UI_COLHEAD=""
		UI_ITEMS=("Replace the old address with the new one")
		if [ -n "$f" ]; then
			UI_ITEMS+=("Undo the last change ($(grep -c . "$f" 2> /dev/null) records from ${when%.log})")
		else
			UI_ITEMS+=("Undo the last change (none recorded)")
		fi
		UI_ITEMS+=("Back")
		UI_CUR=0
		ui_list single || return 0
		case "$UI_CUR" in
			0) if cf_switch; then wait_enter; fi ;;
			1) if cf_undo; then wait_enter; fi ;;
			*) return 0 ;;
		esac
	done
}

#------------------------------- Cloudflare in the report ------------------------
# The addresses of this server according to Hestia: HERE_IP[address]=1 (local and public behind NAT),
# PUBOF[local]=public. The one given with --cf-new-ip also counts as an address of the server.
local_ips() {
	local f x nat
	HERE_IP=() PUBOF=()
	for f in "$L_HESTIA"/data/ips/*; do
		[ -f "$f" ] || continue
		x="${f##*/}"
		is_ipv4 "$x" || continue
		HERE_IP[$x]=1
		PUBOF[$x]="$x"
		nat=$(conf_get "$f" NAT)
		if is_ipv4 "$nat"; then
			HERE_IP[$nat]=1
			PUBOF[$x]="$nat"
		fi
	done
	if is_ipv4 "$CF_NEW_IP"; then HERE_IP[$CF_NEW_IP]=1; fi
	if is_ipv4 "$CF_NEW"; then HERE_IP[$CF_NEW]=1; fi
	return 0
}

# The token and the list of zones for the report (the zones are read once per run).
# Returns 1 on cancel or error.
cf_connect() {
	cf_prepare || return 1
	[ "$CF_READY" = "yes" ] && return 0
	if ! cf_load_zones; then
		warn "Cloudflare refused: $CF_ERR"
		CF_TOKEN=""
		CF_ASK="yes"
		return 1
	fi
	if [ "${#CF_ZONE_ID[@]}" -eq 0 ]; then
		warn "The token works but cannot see any zone - it needs Zone -> Zone -> Read for the zones."
		CF_TOKEN=""
		CF_ASK="yes"
		return 1
	fi
	CF_READY="yes"
	ok "Cloudflare: access to ${#CF_ZONE_ID[@]} zones"
	return 0
}

# the zone a given name is in (the longest match from the end)
cf_zone_of() {
	local h="${1,,}"
	h="${h#\*.}"
	while [[ "$h" == *.* ]]; do
		if [ -n "${CF_ZID[$h]:-}" ]; then
			printf '%s' "$h"
			return 0
		fi
		h="${h#*.}"
	done
	return 1
}

# All records of one zone -> file $TMPD/cfz-ID.tsv (type, name, content, proxy, TTL,
# id, priority). Read once; after a change in Cloudflare the files are deleted.
cf_zone_records() {
	local zid="$1" f page=1
	[[ "$zid" =~ ^[a-f0-9]{32}$ ]] || return 1
	tmp_dir || return 1
	f="$TMPD/cfz-$zid.tsv"
	[ -f "$f" ] && return 0
	: > "$f.part"
	while [ "$page" -le 500 ]; do
		cf_api GET "/zones/$zid/dns_records?per_page=500&page=$page" || {
			rm -f "$f.part"
			return 1
		}
		jq -r '.result[]? | [.type, (.name | ascii_downcase), .content, ((.proxied // false) | tostring),
			((.ttl // 1) | tostring), .id, ((.priority // "") | tostring)] | @tsv' "$TMPD/cf.json" >> "$f.part" 2> /dev/null
		[ "$(jq -r '.result | length' "$TMPD/cf.json" 2> /dev/null)" = "500" ] || break
		page=$((page + 1))
	done
	mv -f "$f.part" "$f"
}

# the SSL/TLS mode of a zone (off|flexible|full|strict) -> CF_ZSSL[zone]; "?" if the token
# has no Zone Settings -> Read permission
cf_zone_ssl() {
	local z="$1" v="?"
	[ -n "${CF_ZSSL[$z]:-}" ] && return 0
	if cf_api GET "/zones/${CF_ZID[$z]}/settings/ssl"; then
		v=$(jq -r '.result.value // "?"' "$TMPD/cf.json" 2> /dev/null)
		[[ "$v" =~ ^[a-z_]+$ ]] || v="?"
	fi
	CF_ZSSL[$z]="$v"
	return 0
}
cf_mode_name() {
	case "$1" in
		off) echo "Off" ;;
		flexible) echo "Flexible" ;;
		full) echo "Full" ;;
		strict) echo "Full (strict)" ;;
		origin_pull) echo "Strict (origin pull)" ;;
		*) echo "" ;;
	esac
}

#------------------------------- Main menu --------------------------------------
# Submenu of "Align": applying, report without changes, undo
menu_sync() {
	while true; do
		UI_TITLE="Aligning $DST_LABEL $WITH_SRC $SRC_LABEL"
		UI_HEAD=("The settings of the old server come from the profile hestia-export.sh uploads next to the archives.")
		UI_COLHEAD=""
		UI_ITEMS=(
			"View the differences and apply what you choose"
			"Report to a file only - nothing changes"
			"Undo changes from earlier alignments (recorded: $(journal_count))"
			"Back"
		)
		UI_CUR=0
		ui_list single || return 0
		case "$UI_CUR" in
			0) if profile_sync; then wait_enter; fi ;;
			1) if profile_report; then wait_enter; fi ;;
			2) if undo_changes; then wait_enter; fi ;;
			*) return 0 ;;
		esac
	done
}

main_menu() {
	local last=0
	while true; do
		UI_QLABEL="exit"
		UI_TITLE="$SRC_LABEL -> $DST_LABEL"
		UI_HEAD=("$TARGET:$SRC_BPATH" "${#ACC_NAME[@]} accounts, ${#ARC_FILE[@]} archives")
		if [ "$HAS_PROFILE" = yes ]; then
			UI_HEAD+=("There is a profile of the old server next to the archives - do \"Align\" before the restore.")
		fi
		UI_COLHEAD=""
		UI_ITEMS=(
			"Choose accounts to restore"
			"Restore ALL accounts (${#ACC_NAME[@]})"
			"Align $DST_LABEL $WITH_SRC $SRC_LABEL - PHP, database, templates, settings (and report, and undo)"
			"Check the sites here - without waiting for DNS"
			"Report on DNS, Cloudflare and SSL - where the traffic of each domain ends up"
			"Cloudflare - change the address of $SRC_LABEL to the address of $DST_LABEL (needs an API token)"
			"Refresh the list of archives"
			"Change the connection"
			"Exit"
		)
		UI_CUR="$last"
		ui_list single || return 0
		UI_QLABEL="back"
		last="$UI_CUR"
		case "$UI_CUR" in
			0)
				if pick_accounts && do_restore; then wait_enter; fi
				;;
			1)
				SELECTED=("${!ACC_NAME[@]}")
				if do_restore; then wait_enter; fi
				;;
			2) menu_sync ;;
			3) if menu_check_sites; then wait_enter; fi ;;
			4) if menu_dns_report; then wait_enter; fi ;;
			5) menu_cloudflare ;;
			6)
				ui_leave
				if open_ssh && load_archives; then
					UI_MSG="The list was refreshed."
				else
					UI_MSG="$CONN_ERR"
					connect_flow
				fi
				;;
			7) connect_flow ;;
			8) return 0 ;;
		esac
	done
}

#------------------------------- Start -------------------------------------------
# Checks the names of the two servers.
set_labels() {
	local x
	for x in "$SRC_LABEL" "$DST_LABEL"; do
		if [ -z "$x" ] || [ "${#x}" -gt 60 ] || [[ "$x" == *[[:cntrl:]]* ]] || [[ "$x" == *[\'\"\`\$%\|\\]* ]]; then
			die "Invalid server name: '$x' - up to 60 characters, no quotes or special characters."
		fi
	done
	[ "$SRC_LABEL" != "$DST_LABEL" ] || die "Both servers have the same name ('$SRC_LABEL') - give them different ones with --src-name and --dst-name."
}

parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
			-H | --host | -p | --port | -u | --user | -b | --bpath | -i | --key | -a | --account | --cf-token-file | --cf-old-ip | --cf-new-ip | --src-name | --dst-name)
				[ $# -ge 2 ] || die "Option $1 needs a value."
				case "$1" in
					--src-name) SRC_LABEL="$2" ;;
					--dst-name) DST_LABEL="$2" ;;
					--cf-token-file) CF_TOKEN_FILE="$2" ;;
					--cf-old-ip) CF_OLD_IP="$2" ;;
					--cf-new-ip) CF_NEW_IP="$2" ;;
					-H | --host) SRC_HOST="$2" ;;
					-p | --port) SRC_PORT="$2" ;;
					-u | --user) SRC_USER="$2" ;;
					-b | --bpath) SRC_BPATH="$2" ;;
					-i | --key) SRC_KEY="$2" ;;
					-a | --account) ACCOUNTS_ARG="$2" ;;
				esac
				shift 2
				;;
			-A | --all)
				ALL_ARG="yes"
				shift
				;;
			--plain)
				PLAIN="yes"
				shift
				;;
			--cf-token | --cf-token=* | --cf-api-token | --cf-api-token=*)
				die "The token is not passed on the command line - it would be visible in the process list and stay in the history. Use --cf-token-file FILE, the variable CF_API_TOKEN, or type it when the script asks for it."
				;;
			-h | --help)
				usage
				exit 0
				;;
			*) die "Unknown parameter: $1 (see --help)" ;;
		esac
	done
}

preflight_local() {
	local c
	[ "$(id -u)" -eq 0 ] || die "Run the script as root (on $DST_LABEL)."
	[ -t 0 ] || die "The script is interactive - run it from a terminal."
	for c in ssh sftp awk sed df stat sort tar stty; do
		command -v "$c" > /dev/null 2>&1 || die "The command '$c' is missing on this server."
	done
	if [ ! -t 1 ] || [ "${TERM:-dumb}" = "dumb" ]; then PLAIN="yes"; fi

	# so that non-Latin letters are counted as characters and not as bytes
	case "$(locale charmap 2> /dev/null)" in
		UTF-8) ;;
		*)
			case "$(locale -a 2> /dev/null | tr '[:upper:]' '[:lower:]')" in
				*c.utf-8* | *c.utf8*) export LC_ALL=C.UTF-8 ;;
			esac
			;;
	esac

	L_HESTIA="${HESTIA:-}"
	if [ -z "$L_HESTIA" ] && [ -r /etc/hestiacp/hestia.conf ]; then
		L_HESTIA=$(sed -n "s/^export HESTIA='\(.*\)'.*/\1/p" /etc/hestiacp/hestia.conf | head -n1)
	fi
	L_HESTIA="${L_HESTIA:-/usr/local/hestia}"
	[ -x "$L_HESTIA/bin/v-restore-user" ] || die "Hestia was not found on this server ($L_HESTIA)."

	L_BACKUP=$(conf_get "$L_HESTIA/conf/hestia.conf" BACKUP)
	L_BACKUP="${L_BACKUP:-/backup}"
	[[ "$L_BACKUP" =~ ^/[A-Za-z0-9._/+@-]*$ ]] || die "The backup folder '$L_BACKUP' contains spaces or special characters."
	mkdir -p "$L_BACKUP" || die "Cannot create $L_BACKUP."

	L_WEBTPL="$L_HESTIA/data/templates/web"
	L_WEB_SYSTEM=$(conf_get "$L_HESTIA/conf/hestia.conf" WEB_SYSTEM)
	L_WEB_BACKEND=$(conf_get "$L_HESTIA/conf/hestia.conf" WEB_BACKEND)
	L_PROXY_SYSTEM=$(conf_get "$L_HESTIA/conf/hestia.conf" PROXY_SYSTEM)
	L_DNS_SYSTEM=$(conf_get "$L_HESTIA/conf/hestia.conf" DNS_SYSTEM)
	L_MAIL_SYSTEM=$(conf_get "$L_HESTIA/conf/hestia.conf" MAIL_SYSTEM)
	[[ "$DNS_RESOLVER" =~ ^[0-9A-Fa-f.:]+$ ]] || die "Invalid DNS_RESOLVER: '$DNS_RESOLVER'"
	[ -z "$CF_OLD_IP" ] || is_ipv4 "$CF_OLD_IP" || die "Invalid old address (--cf-old-ip): '$CF_OLD_IP'"
	[ -z "$CF_NEW_IP" ] || is_ipv4 "$CF_NEW_IP" || die "Invalid new address (--cf-new-ip): '$CF_NEW_IP'"
	[ -z "$CF_TOKEN_FILE" ] || [ -r "$CF_TOKEN_FILE" ] || die "Cannot read the token file: $CF_TOKEN_FILE"
	[[ "$RESTART_WAIT" =~ ^[0-9]{1,4}$ ]] || RESTART_WAIT=150
	[[ "$CHECK_HTTP_PORT" =~ ^[0-9]{1,5}$ ]] || CHECK_HTTP_PORT=80
	[[ "$CHECK_HTTPS_PORT" =~ ^[0-9]{1,5}$ ]] || CHECK_HTTPS_PORT=443
}

setup_log() {
	if mkdir -p "$LOG_DIR" 2> /dev/null; then
		LOG="$LOG_DIR/$(date +%F_%H-%M-%S).log"
		if : > "$LOG" 2> /dev/null; then chmod 600 "$LOG"; else LOG=""; fi
	fi
	log "start"
}

main() {
	local name i found
	local -a names=()
	parse_args "$@"
	set_labels
	preflight_local
	setup_log

	# direct mode: -a list or --all -> without the connection screen and the main menu
	if [ -n "$ACCOUNTS_ARG" ] || [ "$ALL_ARG" = "yes" ]; then
		check_settings || die "$SETTINGS_ERR"
		open_ssh || die "$CONN_ERR"
		load_archives || die "$CONN_ERR"
		if [ "$ALL_ARG" = "yes" ]; then
			SELECTED=("${!ACC_NAME[@]}")
		else
			IFS=', ' read -ra names <<< "$ACCOUNTS_ARG"
			for name in ${names[@]+"${names[@]}"}; do
				found=""
				for i in "${!ACC_NAME[@]}"; do
					[ "${ACC_NAME[$i]}" = "$name" ] && found="$i"
				done
				[ -n "$found" ] || die "There is no archive on $SRC_LABEL for the account '$name'."
				SELECTED+=("$found")
			done
		fi
		do_restore
		ui_leave
		exit "$ANY_FAILED"
	fi

	connect_flow
	main_menu
	ui_leave
	exit "$ANY_FAILED"
}

main "$@"
