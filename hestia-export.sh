#!/usr/bin/env bash
#===============================================================================
#  hestia-export.sh - collects the settings of the OLD server (Server A) into one package,
#  so that the new one (Server B) can be brought in line with it
#
#  Run it as root on the old server. Without --backup it only reads - it changes
#  nothing there. It collects what is NOT part of the account archives:
#      * PHP: versions, apt packages, loaded modules, php.ini (fpm and cli),
#        .ini files added by hand and extensions from outside apt (e.g. ionCube)
#      * MySQL/MariaDB: version, all global variables, a list of the
#        settings given explicitly in the configuration (my.cnf and the files
#        it includes), and the .cnf files themselves (debian.cnf is not taken)
#      * Hestia: templates (web, proxy, PHP-FPM, DNS) and hosting packages
#      * a list of the apt packages installed by hand
#      * global settings: nginx, Apache (and its enabled modules), exim,
#        dovecot, redis, memcached, FTP, fail2ban, sshd, sysctl, cron,
#        panel settings, firewall rules and the address lists
#        they use (e.g. the Cloudflare addresses), time zone
#
#  Passwords and keys are NOT collected: their values in the configurations are replaced
#  with "<removed>", and only harmless keys are taken from hestia.conf.
#  The exception is php.ini - it is taken whole, because it is applied 1:1 on the new server.
#
#  The result (hestia-server-profile.tar.gz) is uploaded over SFTP next to the archives -
#  with the same details Hestia uses to upload the backups (conf/sftp.backup.conf).
#  The password is read from there at the moment of the upload; it is not shown and not
#  written anywhere else. hestia-pull.sh on the new server then takes the file
#  from there - item "Align" in the menu.
#
#  Fresh backup before the move (--backup): after the profile it runs
#  v-backup-user for the chosen accounts, so that nothing changed since the
#  last nightly backup is lost. The archives go where Hestia normally uploads
#  them; Hestia keeps a limited number of archives per account (set by its package),
#  so a new archive makes it delete the oldest one.
#
#  Usage:
#      ./hestia-export.sh                 collects and uploads over SFTP
#      ./hestia-export.sh -o /some/folder only saves the file there, no upload
#      ./hestia-export.sh --backup all    + a fresh backup of all accounts
#      ./hestia-export.sh --backup a,b    + a fresh backup of accounts a and b only
#      -y                                 no confirmation question before the backup
#===============================================================================

set -uo pipefail

#------------------------------ Settings ---------------------------------------
OUT_NAME="${OUT_NAME:-hestia-server-profile.tar.gz}"
OUT_DIR=""          # empty = upload over SFTP; set with -o to save locally
BACKUP_SEL=""       # --backup: accounts for a fresh backup (comma-separated list or all)
ASSUME_YES="no"     # -y
#-------------------------------------------------------------------------------

HESTIA_DIR="${HESTIA:-/usr/local/hestia}"
SFTP_CONF="${SFTP_CONF:-$HESTIA_DIR/conf/sftp.backup.conf}"
PHP_ETC="${PHP_ETC:-/etc/php}"
SYS_ROOT="${SYS_ROOT:-}"        # for tests: a prefix before /etc
MYSQL_ETC="${MYSQL_ETC:-$SYS_ROOT/etc/mysql}"

# Global configurations to collect. Never: keys, certificates, files with
# Hestia credentials, per-domain configurations (those come with the account archives).
GLOBAL_FILES=(
	"/etc/nginx/nginx.conf" "/etc/nginx/conf.d/*.conf" "/etc/nginx/conf.d/*.inc"
	"/etc/apache2/apache2.conf" "/etc/apache2/ports.conf" "/etc/apache2/envvars"
	"/etc/apache2/conf.d/*.conf" "/etc/apache2/conf-enabled/*.conf" "/etc/apache2/mods-enabled/*.conf"
	"/etc/exim4/exim4.conf.template" "/etc/exim4/*.conf" "/etc/exim4/system.filter"
	"/etc/dovecot/dovecot.conf" "/etc/dovecot/conf.d/*.conf"
	"/etc/spamassassin/local.cf" "/etc/clamav/clamd.conf" "/etc/clamav/freshclam.conf"
	"/etc/mysql/my.cnf" "/etc/mysql/mariadb.cnf" "/etc/mysql/conf.d/*.cnf"
	"/etc/mysql/mariadb.conf.d/*.cnf" "/etc/mysql/mysql.conf.d/*.cnf"
	"/etc/redis/redis.conf" "/etc/memcached.conf"
	"/etc/proftpd/proftpd.conf" "/etc/vsftpd.conf"
	"/etc/fail2ban/jail.local" "/etc/fail2ban/jail.d/*"
	"/etc/ssh/sshd_config" "/etc/ssh/sshd_config.d/*.conf"
	"/etc/sysctl.conf" "/etc/sysctl.d/*.conf"
	"/etc/cron.d/*"
)
# keys from hestia.conf that are worth carrying over (no credentials and nothing
# that depends on how the server itself was installed)
HCONF_KEYS='^(BACKUP_GZIP|BACKUP_MODE|DB_PMA_ALIAS|DB_PGA_ALIAS|WEBMAIL_ALIAS|ENFORCE_SUBDOMAIN_OWNERSHIP|DOMAINDIR_WRITABLE|INACTIVE_SESSION_TIMEOUT|LOGIN_STYLE|LANGUAGE|THEME|UPGRADE_SEND_EMAIL|UPGRADE_SEND_EMAIL_LOG|APP_NAME|TITLE|FROM_EMAIL|FROM_NAME|SUBJECT_EMAIL|HIDE_DOCS|POLICY_[A-Z_]+)='

TMP=""
P=""
MY=""
declare -a EXTRA_SO=()

if [ -t 1 ]; then
	C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[1m' C_0=$'\e[0m'
else
	C_R="" C_G="" C_Y="" C_B="" C_0=""
fi
info() { printf '%s==>%s %s\n' "$C_B" "$C_0" "$*"; }
ok() { printf '  %s+%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '  %s!%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
die() {
	printf '%sERROR: %s%s\n' "$C_R" "$*" "$C_0" >&2
	exit 1
}
usage() { sed -n '2,/^#====/{/^#====/d; s/^# \{0,2\}//; p}' "$0"; }

# shellcheck disable=SC2329  # called from a trap
cleanup() { [ -n "$TMP" ] && rm -rf "$TMP"; }
trap cleanup EXIT

conf_get() { sed -n "s/^$2='\(.*\)'.*/\1/p" "$1" 2> /dev/null | head -n1; }

# Removes the values of passwords and keys from a configuration file (stdin -> stdout).
# Applies to commented-out lines too - an old password is often left there.
# The same function is in hestia-pull.sh, so that the files are compared in the same way.
redact() {
	sed -E \
		-e 's/^([[:space:]]*([#;]+[[:space:]]*)?(requirepass|masterauth|masteruser)[[:space:]]+).+$/\1<removed>/I' \
		-e 's/^([[:space:]]*([#;]+[[:space:]]*)?[A-Za-z0-9_.-]*(password|passwd|pass|secret|api_?key|token)[A-Za-z0-9_.-]*[[:space:]]*[=:][[:space:]]*).+$/\1<removed>/I' \
		-e 's/((--?|[?&])(password|passwd|pass|secret|api_?key|token)[= ])[^[:space:]&]+/\1<removed>/Ig' \
		-e 's#(://[^/:@[:space:]]+:)[^@/[:space:]]+@#\1<removed>@#g'
}

# output of "php -m" -> one module per line, in lower case
# (lines with a colon are PHP warnings, not module names)
clean_modules() { grep -E '^[A-Za-z0-9_ .+-]+$' | tr '[:upper:]' '[:lower:]' | LC_ALL=C sort -u; }

# Fallback way to read the server settings from the .cnf files when
# my_print_defaults is missing: the lines from the sections the server reads.
mysql_cnf_options() {
	find "$MYSQL_ETC" -type f -name '*.cnf' ! -name 'debian.cnf' 2> /dev/null | LC_ALL=C sort | while IFS= read -r f; do
		awk '
			/^[[:space:]]*\[/ {
				sec = tolower($0); gsub(/[][[:space:]]/, "", sec)
				on = (sec ~ /^(mysqld|server|mariadb|mariadbd)(-[0-9.]+)?$/); next
			}
			on && !/^[[:space:]]*([#;!]|$)/ { line = $0; sub(/^[[:space:]]+/, "", line); print "--" line }
		' "$f"
	done
}

# query to MySQL/MariaDB as root - with the access Hestia has already set up
my_query() {
	"$MY" -N -B -e "$1" 2> /dev/null && return 0
	if [ -r "$HESTIA_DIR/conf/.mysql.localhost" ]; then
		"$MY" --defaults-extra-file="$HESTIA_DIR/conf/.mysql.localhost" -N -B -e "$1" 2> /dev/null && return 0
	fi
	return 1
}

#------------------------------- Collecting ------------------------------------
collect_meta() {
	local conf="$HESTIA_DIR/conf/hestia.conf" os_id="" os_ver="" os_code=""
	if [ -r /etc/os-release ]; then
		os_id=$(sed -n 's/^ID=//p' /etc/os-release | tr -d '"')
		os_ver=$(sed -n 's/^VERSION_ID=//p' /etc/os-release | tr -d '"')
		os_code=$(sed -n 's/^VERSION_CODENAME=//p' /etc/os-release | tr -d '"')
	fi
	{
		echo "FORMAT=1"
		echo "HOSTNAME=$(hostname -f 2> /dev/null || hostname)"
		echo "DATE=$(date '+%F %T')"
		echo "OS_ID=$os_id"
		echo "OS_VERSION=$os_ver"
		echo "OS_CODENAME=$os_code"
		echo "ARCH=$(dpkg --print-architecture 2> /dev/null || uname -m)"
		echo "MEM_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2> /dev/null)"
		echo "HESTIA_VERSION=$(conf_get "$conf" VERSION)"
		echo "WEB_SYSTEM=$(conf_get "$conf" WEB_SYSTEM)"
		echo "WEB_BACKEND=$(conf_get "$conf" WEB_BACKEND)"
		echo "PROXY_SYSTEM=$(conf_get "$conf" PROXY_SYSTEM)"
		echo "DB_SYSTEM=$(conf_get "$conf" DB_SYSTEM)"
		echo "TIMEZONE=$(timedatectl show -p Timezone --value 2> /dev/null || cat /etc/timezone 2> /dev/null)"
	} > "$P/meta"
}

collect_php() {
	local d v sapi f so ext path name n_ver=0 n_pkg=0 def=""
	mkdir -p "$P/php"
	: > "$P/php/versions"
	: > "$P/php/packages"

	for d in "$PHP_ETC"/*/; do
		[ -d "$d" ] || continue
		v="$(basename "$d")"
		[[ "$v" =~ ^[0-9]+\.[0-9]+$ ]] || continue
		[ -d "${d}fpm" ] || [ -d "${d}cli" ] || continue
		if [ -d "${d}fpm" ]; then
			echo "$v" >> "$P/php/versions"
			n_ver=$((n_ver + 1))
		fi
		mkdir -p "$P/php/$v/mods-available" "$P/php/$v/unpackaged" "$P/php/$v/abs-ext"
		cp "${d}"mods-available/*.ini "$P/php/$v/mods-available/" 2> /dev/null

		for sapi in fpm cli; do
			[ -d "${d}${sapi}" ] || continue
			mkdir -p "$P/php/$v/$sapi" "$P/php/$v/$sapi-conf.d"
			[ -f "${d}${sapi}/php.ini" ] && cp "${d}${sapi}/php.ini" "$P/php/$v/$sapi/php.ini"
			# conf.d: links to mods-available are only listed; real
			# files (.ini placed by hand) are copied
			: > "$P/php/$v/$sapi-conf.d.list"
			for f in "${d}${sapi}"/conf.d/*.ini; do
				[ -e "$f" ] || continue
				if [ -L "$f" ]; then
					basename "$f" >> "$P/php/$v/$sapi-conf.d.list"
				else
					cp "$f" "$P/php/$v/$sapi-conf.d/"
				fi
			done
		done

		# the modules that are actually loaded
		if command -v "php-fpm$v" > /dev/null 2>&1; then
			"php-fpm$v" -m 2> /dev/null < /dev/null | clean_modules > "$P/php/$v/modules-fpm"
		fi
		ext=""
		if command -v "php$v" > /dev/null 2>&1; then
			"php$v" -m 2> /dev/null < /dev/null | clean_modules > "$P/php/$v/modules-cli"
			ext=$("php$v" -r 'echo ini_get("extension_dir");' 2> /dev/null < /dev/null)
		fi
		printf '%s\n' "$ext" > "$P/php/$v/extension_dir"

		# .so files in extension_dir that do not come from an apt package
		if [ -n "$ext" ] && [ -d "$ext" ]; then
			for so in "$ext"/*.so; do
				[ -f "$so" ] || continue
				name="$(basename "$so")"
				[[ "$name" =~ ^[A-Za-z0-9._+-]+$ ]] || continue
				dpkg -S "$so" > /dev/null 2>&1 && continue
				cp "$so" "$P/php/$v/unpackaged/"
				EXTRA_SO+=("PHP $v: $name")
			done
		fi

		# extensions loaded by absolute path outside extension_dir (e.g. ionCube in /usr/local)
		: > "$P/php/$v/abs-ext.list"
		while IFS= read -r path; do
			[[ "$path" =~ ^/[A-Za-z0-9._/+-]+\.so$ ]] || continue
			[ -f "$path" ] || continue
			[ -n "$ext" ] && [[ "$path" == "$ext"/* ]] && continue
			dpkg -S "$path" > /dev/null 2>&1 && continue
			cp "$path" "$P/php/$v/abs-ext/"
			echo "$path" >> "$P/php/$v/abs-ext.list"
			EXTRA_SO+=("PHP $v: $path")
		done < <(cat "${d}"fpm/php.ini "${d}"cli/php.ini "${d}"*/conf.d/*.ini 2> /dev/null \
			| sed -nE 's/^[[:space:]]*(zend_)?extension[[:space:]]*=[[:space:]]*"?([^";[:space:]]+)"?.*/\2/p' \
			| grep '^/' | LC_ALL=C sort -u)
	done

	# the default version: for the sites (www.conf) and for the command line
	for f in "$PHP_ETC"/*/fpm/pool.d/www.conf; do
		[ -e "$f" ] || continue
		def="${f#"$PHP_ETC"/}"
		def="${def%%/*}"
	done
	printf '%s\n' "$def" > "$P/php/default_web"
	if command -v php > /dev/null 2>&1; then
		php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' > "$P/php/default_cli" 2> /dev/null < /dev/null
	fi

	dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\n' 'php*' 2> /dev/null \
		| awk -F'\t' '$1 ~ /^ii/ {print $2}' | LC_ALL=C sort > "$P/php/packages"
	n_pkg=$(wc -l < "$P/php/packages")

	if [ "$n_ver" -eq 0 ]; then
		warn "No PHP-FPM versions found in $PHP_ETC."
	else
		ok "PHP versions: $(tr '\n' ' ' < "$P/php/versions")(default: ${def:-?})"
	fi
	ok "PHP packages: $n_pkg"
	if [ "${#EXTRA_SO[@]}" -gt 0 ]; then
		ok "Extensions from outside apt: ${#EXTRA_SO[@]}"
		printf '      %s\n' "${EXTRA_SO[@]}"
	fi
}

collect_mysql() {
	local n
	mkdir -p "$P/db/mysql"
	MY=$(command -v mariadb || command -v mysql) || {
		warn "No MySQL/MariaDB client - skipping the database."
		return 0
	}
	if ! my_query "SHOW GLOBAL VARIABLES" > "$P/db/mysql/variables" || [ ! -s "$P/db/mysql/variables" ]; then
		rm -f "$P/db/mysql/variables"
		warn "Could not log in to MySQL/MariaDB as root - the database settings were NOT collected."
		return 0
	fi
	my_query "SELECT VERSION()" > "$P/db/mysql/version"
	n=$(wc -l < "$P/db/mysql/variables")

	# Which settings are given explicitly in the configuration (my.cnf and the files
	# it includes) and are not defaults. Only the names are saved - as
	# variable names; the values are taken from the list above.
	{
		my_print_defaults --mysqld 2> /dev/null \
			|| my_print_defaults mysqld server mariadb mariadbd 2> /dev/null \
			|| mysql_cnf_options
	} | sed -E 's/^--//' | awk -F= '{
		k = tolower($1); gsub(/[[:space:]]/, "", k); gsub(/-/, "_", k); sub(/^loose_/, "", k); print k
	}' | grep -E '^[a-z0-9_]+$' | LC_ALL=C sort -u > "$P/db/mysql/explicit"
	# database users that do not come with the Hestia accounts - names only
	my_query "SELECT CONCAT(User,'@',Host) FROM mysql.user" 2> /dev/null | LC_ALL=C sort -u \
		| grep -Ev "^(root|mysql|mariadb\.sys|mysql\.sys|mysql\.session|mysql\.infoschema|debian-sys-maint|PUBLIC|phpmyadmin|pma|roundcube)?@" \
		| grep -vFf <(grep -ho "DBUSER='[^']*'" "$HESTIA_DIR"/data/users/*/db.conf 2> /dev/null | cut -d"'" -f2 | sed 's/$/@/' | LC_ALL=C sort -u) \
			> "$P/db/mysql/extra-users"
	ok "MySQL/MariaDB: $(cat "$P/db/mysql/version"), $n variables, $(wc -l < "$P/db/mysql/explicit") set in the configuration"
}

collect_pgsql() {
	command -v psql > /dev/null 2>&1 && id postgres > /dev/null 2>&1 || return 0
	mkdir -p "$P/db/pgsql"
	if su -s /bin/sh postgres -c "psql -At -F '	' -c \"SELECT name, setting FROM pg_settings WHERE source NOT IN ('default','override') ORDER BY 1\"" \
		> "$P/db/pgsql/settings" 2> /dev/null && [ -s "$P/db/pgsql/settings" ]; then
		su -s /bin/sh postgres -c "psql -At -c 'SHOW server_version'" > "$P/db/pgsql/version" 2> /dev/null
		ok "PostgreSQL: $(cat "$P/db/pgsql/version" 2> /dev/null), $(wc -l < "$P/db/pgsql/settings") changed settings"
	else
		rm -rf "$P/db/pgsql"
	fi
}

# The global settings of the server: service configurations (without passwords),
# enabled Apache modules, panel settings, firewall, cron.
collect_global() {
	local G="$P/global" pat f rel name n=0 red=0
	mkdir -p "$G/files"
	for pat in "${GLOBAL_FILES[@]}"; do
		while IFS= read -r f; do
			[ -f "$f" ] || continue
			rel="${f#"$SYS_ROOT"}"
			name="${rel##*/}"
			[[ "$rel" =~ ^/[A-Za-z0-9._/+@-]+$ ]] || continue
			# keys and certificates - never; files named after an IP address belong to this server
			[[ "$name" =~ \.(key|pem|crt|p12|pfx|csr)$ ]] && continue
			# files that are a secret in themselves (e.g. the SRS key of exim)
			[[ "$name" =~ ^(srs\.conf|debian\.cnf|.*passwd.*|.*secret.*|\.htpasswd)$ ]] && continue
			[[ "$name" =~ ^[0-9.]+\.conf$ ]] && continue
			[ "$(stat -c %s "$f" 2> /dev/null || echo 0)" -le 1048576 ] || continue
			grep -Iq . "$f" 2> /dev/null || [ ! -s "$f" ] || continue        # text files only
			mkdir -p "$G/files$(dirname "$rel")"
			redact < "$f" > "$G/files$rel"
			n=$((n + 1))
			grep -q '<removed>' "$G/files$rel" && red=$((red + 1))
		done < <(compgen -G "$SYS_ROOT$pat")
	done
	crontab -l -u root 2> /dev/null | redact > "$G/crontab-root"

	if command -v a2query > /dev/null 2>&1; then
		a2query -m 2> /dev/null | awk '{print $1}' | LC_ALL=C sort -u > "$G/apache-mods"
	fi
	grep -E "$HCONF_KEYS" "$HESTIA_DIR/conf/hestia.conf" 2> /dev/null > "$G/hestia.conf"
	[ -f "$HESTIA_DIR/data/firewall/rules.conf" ] && cp "$HESTIA_DIR/data/firewall/rules.conf" "$G/firewall-rules.conf"
	# address lists used by the rules (ipset - e.g. the Cloudflare addresses)
	[ -s "$HESTIA_DIR/data/firewall/ipset.conf" ] && redact < "$HESTIA_DIR/data/firewall/ipset.conf" > "$G/firewall-ipset.conf"

	ok "Global configurations: $n files (passwords removed in $red)"
	[ -s "$G/apache-mods" ] && ok "Apache modules: $(wc -l < "$G/apache-mods")"
	[ -s "$G/firewall-rules.conf" ] && ok "Firewall rules: $(wc -l < "$G/firewall-rules.conf")"
	[ -s "$G/firewall-ipset.conf" ] && ok "Firewall address lists: $(wc -l < "$G/firewall-ipset.conf")"
	return 0
}

collect_hestia() {
	local sub src f n_tpl=0 n_pkg=0
	mkdir -p "$P/hestia/packages" "$P/hestia/templates"
	[ -d "$HESTIA_DIR/data" ] || {
		warn "Hestia not found in $HESTIA_DIR - skipping the templates."
		return 0
	}
	for f in "$HESTIA_DIR"/data/packages/*.pkg; do
		[ -f "$f" ] || continue
		[[ "$(basename "$f")" =~ ^[A-Za-z0-9._-]+\.pkg$ ]] || continue
		cp "$f" "$P/hestia/packages/"
		n_pkg=$((n_pkg + 1))
	done
	for sub in web/nginx web/apache2 web/php-fpm dns; do
		src="$HESTIA_DIR/data/templates/$sub"
		[ -d "$src" ] || continue
		while IFS= read -r f; do
			[[ "$f" =~ ^[A-Za-z0-9._/+-]+$ ]] || continue
			mkdir -p "$P/hestia/templates/$sub/$(dirname "$f")"
			cp "$src/$f" "$P/hestia/templates/$sub/$f"
			n_tpl=$((n_tpl + 1))
		done < <(cd "$src" && find . -type f | sed 's|^\./||')
	done
	ok "Hestia: $n_tpl templates, $n_pkg hosting packages"
}

collect_apt() {
	mkdir -p "$P/apt"
	apt-mark showmanual 2> /dev/null | LC_ALL=C sort > "$P/apt/manual"
	ok "apt packages installed by hand: $(wc -l < "$P/apt/manual")"
}

#------------------------------- Upload ------------------------------------------
sftp_conf() { sed -n "s/^$1='\(.*\)'[[:space:]]*$/\1/p" "$SFTP_CONF" 2> /dev/null | head -n1; }

# upload_sftp FILE NAME - uploads the file next to the archives under the given name, with the same
# host, port, user and folder Hestia uses to upload the backups. The password goes
# to ssh through a helper program (askpass), not on the command line; it is not printed on
# the screen or in logs. Returns 1 if the upload fails.
upload_sftp() {
	local file="$1" name="$2" host user port bpath pkey remote batch ask out rc hk
	local -a opts
	[ -r "$SFTP_CONF" ] || die "$SFTP_CONF is missing - no SFTP backup is set up on this server. Run with -o FOLDER and upload the file next to the archives by hand."
	host=$(sftp_conf HOST)
	user=$(sftp_conf USERNAME)
	port=$(sftp_conf PORT)
	bpath=$(sftp_conf BPATH)
	pkey=$(sftp_conf PRIVATEKEY)
	port="${port:-22}"
	bpath="${bpath%/}"
	[[ "$host" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "Unexpected HOST in $SFTP_CONF."
	[[ "$user" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "Unexpected USERNAME in $SFTP_CONF."
	[[ "$port" =~ ^[0-9]{1,5}$ ]] || die "Unexpected PORT in $SFTP_CONF."
	[[ "$bpath" =~ ^[A-Za-z0-9._/+@-]*$ ]] || die "BPATH in $SFTP_CONF contains spaces or special characters - run with -o FOLDER."
	[[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "Unexpected file name for the upload: '$name'."
	[ -n "$(sftp_conf PASSWORD)" ] || die "There is no password/key in $SFTP_CONF."

	remote="${bpath:+$bpath/}$name"
	batch="$TMP/sftp.batch"
	{
		[ -n "$bpath" ] && echo "-mkdir \"$bpath\""
		echo "put \"$file\" \"$remote.part\""
		echo "-rm \"$remote\""
		echo "rename \"$remote.part\" \"$remote\""
		echo "chmod 640 \"$remote\""
	} > "$batch"
	# an unknown host is accepted, a changed key is not; an older OpenSSH does not know
	# accept-new, there "no" is used, as Hestia itself does
	hk="accept-new"
	ssh -o StrictHostKeyChecking=accept-new -G localhost > /dev/null 2>&1 || hk="no"
	# BatchMode=no must come before -b, otherwise sftp forbids password login
	opts=(-o BatchMode=no -o "StrictHostKeyChecking=$hk" -o ConnectTimeout=20
		-o NumberOfPasswordPrompts=1 -P "$port" -b "$batch")

	info "Uploading next to the archives: $user@$host:$port -> $remote ($(du -h "$file" 2> /dev/null | cut -f1))"
	[ "$(stat -c %s "$file" 2> /dev/null || echo 0)" -gt 209715200 ] && echo "    The file is large - nothing will appear on the screen while it uploads."
	if [ "$pkey" = "yes" ]; then
		# with key access Hestia keeps the path to the key in the PASSWORD field
		out=$(sftp -i "$(sftp_conf PASSWORD)" -o PreferredAuthentications=publickey "${opts[@]}" "$user@$host" < /dev/null 2>&1)
		rc=$?
	else
		ask="$TMP/askpass.sh"
		cat > "$ask" << 'EOS'
#!/bin/sh
# answers only a question for a password; anything else (e.g. an unknown host key) - no
case "$1" in
	*[Pp]assword*) printf '%s\n' "$HEXPORT_SFTP_PW" ;;
	*) exit 1 ;;
esac
EOS
		chmod 700 "$ask"
		if command -v setsid > /dev/null 2>&1; then
			out=$(HEXPORT_SFTP_PW="$(sftp_conf PASSWORD)" SSH_ASKPASS="$ask" SSH_ASKPASS_REQUIRE=force \
				DISPLAY="${DISPLAY:-none:0}" setsid -w sftp "${opts[@]}" "$user@$host" < /dev/null 2>&1)
		else
			out=$(HEXPORT_SFTP_PW="$(sftp_conf PASSWORD)" SSH_ASKPASS="$ask" SSH_ASKPASS_REQUIRE=force \
				DISPLAY="${DISPLAY:-none:0}" sftp "${opts[@]}" "$user@$host" < /dev/null 2>&1)
		fi
		rc=$?
	fi
	if [ "$rc" -ne 0 ]; then
		printf '%s\n' "$out" | grep -v '^sftp> ' | tail -n 4 >&2
		warn "Uploading $name failed (sftp code $rc)."
		return 1
	fi
	ok "Uploaded: $remote"
}

#------------------------------- Fresh backup ------------------------------------
# Runs v-backup-user for the chosen accounts - so that the archives also include everything
# changed since the last nightly backup. Returns 1 if any backup failed.
fresh_backups() {
	local sel="$1" u d rc ans bsys bdir i=0 f why
	local -a users=() failed=() local_only=() elsewhere=()
	[ -x "$HESTIA_DIR/bin/v-backup-user" ] || die "There is no $HESTIA_DIR/bin/v-backup-user on this server."
	if [ "$sel" = "all" ]; then
		for d in "$HESTIA_DIR"/data/users/*/; do
			[ -f "${d}user.conf" ] || continue
			u="${d%/}"
			users+=("${u##*/}")
		done
	else
		for u in ${sel//,/ }; do
			[[ "$u" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && [ -f "$HESTIA_DIR/data/users/$u/user.conf" ] \
				|| die "There is no account '$u' on this server."
			users+=("$u")
		done
	fi
	[ "${#users[@]}" -gt 0 ] || die "There are no accounts to back up."
	bsys=$(conf_get "$HESTIA_DIR/conf/hestia.conf" BACKUP_SYSTEM)
	bdir=$(conf_get "$HESTIA_DIR/conf/hestia.conf" BACKUP)
	bdir="${bdir:-/backup}"

	echo
	info "Fresh backup of ${#users[@]} accounts"
	echo "    ${users[*]}" | fold -s -w 100 | sed '2,$s/^/    /'
	echo "    Hestia makes it (v-backup-user) and sends the archives where it normally sends them: ${bsys:-?}."
	echo "    Hestia keeps a limited number of archives per account (set by its package) - with a new archive"
	echo "    the oldest one is deleted. Under a high load it waits before it starts."
	if [ "$ASSUME_YES" != "yes" ]; then
		[ -t 0 ] || die "The backup needs a confirmation - run with -y if you are not on a terminal."
		read -r -p "    Start? [y/N] " ans || exit 1
		case "$ans" in
			y | Y | yes) ;;
			*)
				warn "Declined - no backup was made."
				return 0
				;;
		esac
	fi

	for u in "${users[@]}"; do
		i=$((i + 1))
		echo
		info "[$i/${#users[@]}] $u"
		: > "$TMP/stamp"
		"$HESTIA_DIR/bin/v-backup-user" "$u" no 2>&1 < /dev/null | sed 's/^/      /'
		rc="${PIPESTATUS[0]}"
		case "$rc" in
			0)
				ok "$u - done"
				# if Hestia does not upload over SFTP, the archive is only on this disk - it is uploaded from here
				if [[ ",$bsys," != *",sftp,"* ]]; then
					f=$(find "$bdir" -maxdepth 1 -type f -name "$u.*.tar" -newer "$TMP/stamp" 2> /dev/null | LC_ALL=C sort | tail -n1)
					if [ -n "$f" ] && [ -z "$OUT_DIR" ] && [ -r "$SFTP_CONF" ]; then
						upload_sftp "$f" "${f##*/}" || local_only+=("$f")
					elif [ -n "$f" ]; then
						local_only+=("$f")
					else
						# Hestia sent it elsewhere (ftp, b2, rclone) and left no copy here
						elsewhere+=("$u")
					fi
				fi
				continue
				;;
			5) why="the account is suspended - Hestia does not back it up" ;;
			8) why="there is not enough free space for the backup" ;;
			11) why="backups are turned off for this account (its package allows 0 backups)" ;;
			*) why="v-backup-user returned code $rc - see the output above" ;;
		esac
		warn "$u - $why"
		failed+=("$u - $why")
	done

	echo
	info "Fresh backup: $((${#users[@]} - ${#failed[@]})) done, ${#failed[@]} failed"
	for f in ${failed[@]+"${failed[@]}"}; do echo "    ! $f"; done
	if [ "${#local_only[@]}" -gt 0 ]; then
		echo "    These archives are only on this server - upload them next to the others by hand:"
		printf '        %s\n' "${local_only[@]}"
	fi
	if [ "${#elsewhere[@]}" -gt 0 ]; then
		echo "    Hestia here does not upload over SFTP (BACKUP_SYSTEM='$bsys') and left no copy on the disk for:"
		echo "        ${elsewhere[*]}"
		echo "    Their new archives are where Hestia sends them - hestia-pull.sh will not see them until you put them next to the others."
	fi
	echo "    On the new server (Server B): ./hestia-pull.sh -> \"Refresh the list of archives\" -> restore (the newest archive is used)."
	[ "${#failed[@]}" -eq 0 ]
}

#------------------------------- Start -------------------------------------------
main() {
	local out size u rc=0
	while [ $# -gt 0 ]; do
		case "$1" in
			-B | --backup)
				[ $# -ge 2 ] || die "Option $1 needs a list of accounts (comma-separated) or all."
				BACKUP_SEL="$2"
				shift 2
				;;
			-y | --yes)
				ASSUME_YES="yes"
				shift
				;;
			-o | --out)
				[ $# -ge 2 ] || die "Option $1 needs a folder."
				OUT_DIR="$2"
				shift 2
				;;
			-h | --help)
				usage
				exit 0
				;;
			*) die "Unknown parameter: $1 (see --help)" ;;
		esac
	done

	[ "$(id -u)" -eq 0 ] || die "Run the script as root."
	if [ -n "$BACKUP_SEL" ]; then
		[[ "$BACKUP_SEL" =~ ^[A-Za-z0-9][A-Za-z0-9._,-]*$ ]] || die "--backup needs a comma-separated list of accounts, or all."
		[ -x "$HESTIA_DIR/bin/v-backup-user" ] || die "There is no $HESTIA_DIR/bin/v-backup-user on this server."
		if [ "$BACKUP_SEL" != "all" ]; then
			for u in ${BACKUP_SEL//,/ }; do
				[ -f "$HESTIA_DIR/data/users/$u/user.conf" ] || die "There is no account '$u' on this server."
			done
		fi
	fi
	if [ -n "$OUT_DIR" ]; then
		OUT_DIR="${OUT_DIR%/}"
		[ -d "$OUT_DIR" ] || die "The folder '$OUT_DIR' does not exist on this server."
	else
		[ -r "$SFTP_CONF" ] || die "$SFTP_CONF is missing - no SFTP backup is set up on this server. Run with -o FOLDER and upload the file next to the archives by hand."
		command -v sftp > /dev/null 2>&1 || die "The sftp command is missing."
	fi

	TMP=$(mktemp -d) || die "Cannot create a temporary folder."
	P="$TMP/profile"
	mkdir -p "$P"

	info "Collecting the settings of $(hostname -f 2> /dev/null || hostname)"
	collect_meta
	collect_php
	collect_mysql
	collect_pgsql
	collect_hestia
	collect_apt
	collect_global

	out="$TMP/$OUT_NAME"
	tar -czf "$out" -C "$TMP" profile || die "Cannot create the package."
	chmod 600 "$out"
	size=$(du -h "$out" | cut -f1)
	echo
	if [ -n "$OUT_DIR" ]; then
		cp "$out" "$OUT_DIR/$OUT_NAME" || die "Cannot write to $OUT_DIR"
		chmod 600 "$OUT_DIR/$OUT_NAME"
		info "Done: $OUT_DIR/$OUT_NAME ($size) - upload it next to the archives."
	else
		upload_sftp "$out" "$OUT_NAME" || die "Check $SFTP_CONF or run with -o FOLDER."
		info "Done ($size)."
	fi
	echo "    On the new server (Server B): ./hestia-pull.sh -> item \"Align\" in the menu"

	if [ -n "$BACKUP_SEL" ]; then
		fresh_backups "$BACKUP_SEL" || rc=1
	fi
	return "$rc"
}

main "$@"
