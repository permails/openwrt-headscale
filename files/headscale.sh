#!/bin/sh
# Headscale configuration generator, storage detector, and RAM-DB sync helper for OpenWrt
# Generates /var/etc/headscale/config.yaml from /etc/config/headscale
# Copyright (C) 2026 permails <logo@permails.com>
#
# This is free software, licensed under the Apache License, Version 2.0.
#

CONF_DIR="/var/etc/headscale"
CONF_FILE="$CONF_DIR/config.yaml"
RUN_DIR="/var/run/headscale"
STATE_FILE="$RUN_DIR/storage.state"
RAM_DB_DIR="/tmp/headscale"
RAM_DB_FILE="$RAM_DB_DIR/db.sqlite"
SYNC_LOCK="/var/lock/headscale-db-sync.lock"

json_escape() {
	printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

file_size() {
	[ -f "$1" ] && wc -c < "$1" 2>/dev/null | tr -d ' \n' || printf '0'
}

file_mtime() {
	[ -f "$1" ] || { printf '0'; return 0; }
	date -r "$1" +%s 2>/dev/null || printf '0'
}

is_valid_sqlite() {
	local f="$1"
	[ -s "$f" ] || return 1
	dd if="$f" bs=15 count=1 2>/dev/null | grep -q "^SQLite format 3"
}

headscale_daemon_running() {
	local pid
	for pid in $(pidof headscale 2>/dev/null); do
		if grep -qa "serve" "/proc/$pid/cmdline" 2>/dev/null; then
			return 0
		fi
	done
	return 1
}

find_mount_for_path() {
	local p="$1"
	local mnt_best="" dev_best="" fs_best="" opts_best=""
	local m_dev m_mnt m_fs m_opts

	while [ ! -e "$p" ] && [ "$p" != "/" ]; do
		p=$(dirname "$p")
	done
	[ -z "$p" ] && p="/"

	while read -r m_dev m_mnt m_fs m_opts _; do
		case "$p" in
			"$m_mnt"|"$m_mnt"/*)
				if [ "${#m_mnt}" -gt "${#mnt_best}" ]; then
					mnt_best="$m_mnt"
					dev_best="$m_dev"
					fs_best="$m_fs"
					opts_best="$m_opts"
				fi
				;;
		esac
		if [ "$m_mnt" = "/" ] && [ -z "$mnt_best" ]; then
			mnt_best="/"
			dev_best="$m_dev"
			fs_best="$m_fs"
			opts_best="$m_opts"
		fi
	done < /proc/mounts

	MOUNT_DEV="$dev_best"
	MOUNT_POINT="$mnt_best"
	MOUNT_FS="$fs_best"
	MOUNT_OPTS="$opts_best"
}

detect_storage_info() {
	local target_path="$1"
	local probe_dir upper_dir loop_name backing sys_path blk_name mmc_type
	local depth=0

	DETECT_MEDIA="unknown"
	DETECT_FSTYPE=""
	DETECT_DEVICE=""
	DETECT_BUS="unknown"
	DETECT_AUTO_MODE="ram"

	probe_dir=$(dirname "$target_path")
	while [ ! -d "$probe_dir" ] && [ "$probe_dir" != "/" ]; do
		probe_dir=$(dirname "$probe_dir")
	done
	[ -z "$probe_dir" ] && probe_dir="/etc"

	while [ "$depth" -lt 4 ]; do
		depth=$((depth + 1))
		find_mount_for_path "$probe_dir"
		DETECT_DEVICE="$MOUNT_DEV"
		DETECT_FSTYPE="$MOUNT_FS"

		if [ "$MOUNT_FS" = "overlay" ]; then
			upper_dir=$(printf '%s' "$MOUNT_OPTS" | tr ',' '\n' | sed -n 's/^upperdir=//p' | head -n 1)
			[ -n "$upper_dir" ] || upper_dir="/overlay"
			if [ -d "$upper_dir" ]; then
				probe_dir=$(dirname "$upper_dir")
				[ -d "/overlay" ] && [ "$probe_dir" = "/" ] && probe_dir="/overlay"
				continue
			fi
		fi

		case "$MOUNT_DEV" in
			/dev/loop*)
				loop_name="${MOUNT_DEV#/dev/}"
				if [ -r "/sys/block/$loop_name/loop/backing_file" ]; then
					backing=$(cat "/sys/block/$loop_name/loop/backing_file" 2>/dev/null)
					case "$backing" in
						/dev/*)
							MOUNT_DEV="$backing"
							DETECT_DEVICE="$backing"
							;;
						/*)
							probe_dir=$(dirname "$backing")
							continue
							;;
					esac
				fi
				;;
		esac
		break
	done

	case "$DETECT_FSTYPE" in
		tmpfs|ramfs)
			DETECT_MEDIA="ram"
			DETECT_BUS="tmpfs"
			DETECT_AUTO_MODE="ram"
			return 0
			;;
		ubifs|jffs2)
			DETECT_MEDIA="flash"
			DETECT_BUS="$DETECT_FSTYPE"
			DETECT_AUTO_MODE="ram"
			return 0
			;;
	esac

	case "$DETECT_DEVICE" in
		/dev/ubi*|/dev/mtdblock*|ubi*:*)
			DETECT_MEDIA="flash"
			DETECT_BUS="mtd-ubi"
			DETECT_AUTO_MODE="ram"
			return 0
			;;
	esac

	blk_name="${DETECT_DEVICE#/dev/}"
	case "$blk_name" in
		mmcblk[0-9]*p[0-9]*) blk_name="${blk_name%p[0-9]*}" ;;
		nvme[0-9]*n[0-9]*p[0-9]*) blk_name="${blk_name%p[0-9]*}" ;;
		loop[0-9]*p[0-9]*) blk_name="${blk_name%p[0-9]*}" ;;
		[hsv]d[a-z]*[0-9]*|xvd[a-z]*[0-9]*) blk_name=$(printf '%s' "$blk_name" | sed 's/[0-9]*$//') ;;
	esac

	sys_path=$(readlink -f "/sys/block/$blk_name" 2>/dev/null)
	case "$sys_path" in
		*"/mtd/"*|*"/ubi/"*)
			DETECT_MEDIA="flash"
			DETECT_BUS="mtd-ubi"
			DETECT_AUTO_MODE="ram"
			return 0
			;;
	esac

	case "$blk_name" in
		mmcblk*)
			mmc_type=$(cat "/sys/block/$blk_name/device/type" 2>/dev/null | tr -d ' \r\n')
			if [ "$mmc_type" = "MMC" ]; then
				DETECT_MEDIA="emmc"
				DETECT_BUS="mmc"
				DETECT_AUTO_MODE="direct"
			else
				DETECT_MEDIA="sd"
				DETECT_BUS="sd"
				DETECT_AUTO_MODE="ram"
			fi
			return 0
			;;
		sd*)
			case "$sys_path" in
				*"/usb"*)
					DETECT_MEDIA="usb"
					DETECT_BUS="usb"
					DETECT_AUTO_MODE="direct"
					;;
				*)
					DETECT_MEDIA="disk"
					DETECT_BUS="sata-scsi"
					DETECT_AUTO_MODE="direct"
					;;
			esac
			return 0
			;;
		nvme*)
			DETECT_MEDIA="disk"
			DETECT_BUS="nvme"
			DETECT_AUTO_MODE="direct"
			return 0
			;;
		vd*|hd*|xvd*)
			DETECT_MEDIA="disk"
			DETECT_BUS="block"
			DETECT_AUTO_MODE="direct"
			return 0
			;;
	esac

	# Conservative fallback: only well-known standard block filesystems without mtd/sd markers use direct
	case "$DETECT_FSTYPE" in
		ext2|ext3|ext4|f2fs|btrfs|xfs)
			DETECT_MEDIA="disk"
			DETECT_BUS="block"
			DETECT_AUTO_MODE="direct"
			;;
		*)
			DETECT_MEDIA="flash"
			DETECT_BUS="embedded"
			DETECT_AUTO_MODE="ram"
			;;
	esac
}

load_storage_uci() {
	. /lib/functions.sh
	config_load headscale
	config_get STORAGE_MODE database storage_mode "auto"
	config_get PERSIST_DB database sqlite_path "/etc/headscale/db.sqlite"

	case "$STORAGE_MODE" in
		auto|ram|direct) ;;
		*) STORAGE_MODE="auto" ;;
	esac
	[ -n "$PERSIST_DB" ] || PERSIST_DB="/etc/headscale/db.sqlite"
}

resolve_effective_mode() {
	local configured="$1"
	local auto_mode="$2"
	case "$configured" in
		ram) printf 'ram' ;;
		direct) printf 'direct' ;;
		*) printf '%s' "$auto_mode" ;;
	esac
}

sync_ram_to_persist() {
	local persist_db="$1"
	local ram_db="$2"
	local snap_file="${ram_db}.snap"
	local persist_dir
	local rc=0

	[ -s "$ram_db" ] || return 0
	mkdir -p "${SYNC_LOCK%/*}"

	(
		local waited=0
		while ! flock -x -n 200 2>/dev/null; do
			[ "$waited" -ge 50 ] && exit 1
			sleep 0.2 2>/dev/null || sleep 1
			waited=$((waited + 1))
		done

		if command -v sqlite3 >/dev/null 2>&1; then
			rm -f "$snap_file"
			if ! sqlite3 "$ram_db" ".backup '$snap_file'" >/dev/null 2>&1; then
				rm -f "$snap_file"
				exit 1
			fi
			if [ "$(sqlite3 "$snap_file" "PRAGMA quick_check;" 2>/dev/null)" != "ok" ]; then
				rm -f "$snap_file"
				exit 1
			fi
		else
			if [ -s "${ram_db}-wal" ] && headscale_daemon_running; then
				# Headscale keeps active writes in -wal while running; caller should quiesce first
				exit 2
			fi
			cp -f "$ram_db" "$snap_file" || { rm -f "$snap_file"; exit 1; }
		fi

		if ! is_valid_sqlite "$snap_file"; then
			rm -f "$snap_file"
			# If headscale failed during cold init before writing page 1, keep persist untouched
			if [ ! -f "$persist_db" ]; then
				exit 0
			fi
			exit 1
		fi

		if [ -f "$persist_db" ] && cmp -s "$snap_file" "$persist_db"; then
			rm -f "$snap_file"
			exit 0
		fi

		persist_dir=$(dirname "$persist_db")
		mkdir -p "$persist_dir"
		if ! cp -f "$snap_file" "${persist_db}.tmp"; then
			rm -f "$snap_file" "${persist_db}.tmp"
			exit 1
		fi
		sync
		if [ -f "$persist_db" ] && is_valid_sqlite "$persist_db"; then
			mv -f "$persist_db" "${persist_db}.bak"
		fi
		mv -f "${persist_db}.tmp" "$persist_db"
		chmod 600 "$persist_db" 2>/dev/null
		sync
		rm -f "$snap_file"
		exit 0
	) 200>"$SYNC_LOCK"
	rc=$?
	return $rc
}

prepare_ram_db() {
	local persist_db="$1"
	local ram_db="$2"
	local src=""

	mkdir -p "$RAM_DB_DIR"
	if is_valid_sqlite "$ram_db"; then
		return 0
	fi

	if is_valid_sqlite "$persist_db"; then
		src="$persist_db"
	elif is_valid_sqlite "${persist_db}.tmp"; then
		src="${persist_db}.tmp"
	elif is_valid_sqlite "${persist_db}.bak"; then
		src="${persist_db}.bak"
	fi

	if [ -n "$src" ]; then
		cp -f "$src" "${ram_db}.init" && mv -f "${ram_db}.init" "$ram_db"
		chmod 600 "$ram_db" 2>/dev/null
		if [ "$src" = "$persist_db" ]; then
			[ -s "${persist_db}-wal" ] && cp -f "${persist_db}-wal" "${ram_db}-wal"
			[ -s "${persist_db}-shm" ] && cp -f "${persist_db}-shm" "${ram_db}-shm"
		fi
	fi
}

cmd_probe() {
	local override_path="$1"
	local effective_mode active_mode dirty="false" wal_active="false"
	local persist_exists="false" runtime_exists="false" bak_exists="false"
	local has_sqlite3="false" daemon_running="false"
	local runtime_path p_size p_mtime r_size

	load_storage_uci
	[ -n "$override_path" ] && PERSIST_DB="$override_path"

	detect_storage_info "$PERSIST_DB"
	effective_mode=$(resolve_effective_mode "$STORAGE_MODE" "$DETECT_AUTO_MODE")

	active_mode="$effective_mode"
	runtime_path="$PERSIST_DB"
	if [ -f "$STATE_FILE" ]; then
		. "$STATE_FILE"
		[ -n "$RUNTIME_MODE" ] && active_mode="$RUNTIME_MODE"
		[ -n "$RUNTIME_DB" ] && runtime_path="$RUNTIME_DB"
	elif [ "$effective_mode" = "ram" ]; then
		runtime_path="$RAM_DB_FILE"
	fi

	[ -f "$PERSIST_DB" ] && persist_exists="true"
	[ -f "$RAM_DB_FILE" ] && runtime_exists="true"
	[ -f "${PERSIST_DB}.bak" ] && bak_exists="true"
	[ -s "${RAM_DB_FILE}-wal" ] && wal_active="true"
	command -v sqlite3 >/dev/null 2>&1 && has_sqlite3="true"
	headscale_daemon_running && daemon_running="true"

	if [ "$runtime_exists" = "true" ]; then
		if [ "$wal_active" = "true" ] || [ "$persist_exists" = "false" ] || ! cmp -s "$RAM_DB_FILE" "$PERSIST_DB" 2>/dev/null; then
			dirty="true"
		fi
	fi

	p_size=$(file_size "$PERSIST_DB")
	p_mtime=$(file_mtime "$PERSIST_DB")
	r_size=$(file_size "$RAM_DB_FILE")

	printf '{'
	printf '"media":"%s",' "$(json_escape "$DETECT_MEDIA")"
	printf '"fstype":"%s",' "$(json_escape "$DETECT_FSTYPE")"
	printf '"device":"%s",' "$(json_escape "$DETECT_DEVICE")"
	printf '"bus":"%s",' "$(json_escape "$DETECT_BUS")"
	printf '"configured_mode":"%s",' "$(json_escape "$STORAGE_MODE")"
	printf '"auto_mode":"%s",' "$(json_escape "$DETECT_AUTO_MODE")"
	printf '"effective_mode":"%s",' "$(json_escape "$effective_mode")"
	printf '"active_mode":"%s",' "$(json_escape "$active_mode")"
	printf '"persist_path":"%s",' "$(json_escape "$PERSIST_DB")"
	printf '"runtime_path":"%s",' "$(json_escape "$runtime_path")"
	printf '"persist_exists":%s,' "$persist_exists"
	printf '"persist_size":%s,' "${p_size:-0}"
	printf '"persist_mtime":%s,' "${p_mtime:-0}"
	printf '"runtime_exists":%s,' "$runtime_exists"
	printf '"runtime_size":%s,' "${r_size:-0}"
	printf '"bak_exists":%s,' "$bak_exists"
	printf '"wal_active":%s,' "$wal_active"
	printf '"dirty":%s,' "$dirty"
	printf '"has_sqlite3":%s,' "$has_sqlite3"
	printf '"daemon_running":%s' "$daemon_running"
	printf '}\n'
}

cmd_sync() {
	local target_persist="$1"
	local target_ram="$RAM_DB_FILE"

	load_storage_uci
	if [ -z "$target_persist" ] && [ -f "$STATE_FILE" ]; then
		. "$STATE_FILE"
		[ -n "$PERSIST_DB_STATE" ] && target_persist="$PERSIST_DB_STATE"
		[ -n "$RUNTIME_DB" ] && [ "$RUNTIME_MODE" = "ram" ] && target_ram="$RUNTIME_DB"
	fi
	[ -n "$target_persist" ] || target_persist="$PERSIST_DB"

	if [ ! -s "$target_ram" ]; then
		return 0
	fi

	sync_ram_to_persist "$target_persist" "$target_ram"
}

case "$1" in
	probe)
		cmd_probe "$2"
		exit $?
		;;
	sync)
		cmd_sync "$2"
		exit $?
		;;
esac

mkdir -p "$CONF_DIR"
mkdir -p /etc/headscale
mkdir -p "$RUN_DIR"
mkdir -p /var/log/headscale

# Default HuJSON policy file if not existing
if [ ! -f /etc/headscale/acl.hujson ]; then
	cat << 'EOF' > /etc/headscale/acl.hujson
{
  "acls": [
    {
      "action": "accept",
      "src": ["*"],
      "dst": ["*:*"]
    }
  ]
}
EOF
fi

# Load UCI config
. /lib/functions.sh

config_load headscale

# Server section
config_get server_url server server_url "http://127.0.0.1:8080"
config_get listen_addr server listen_addr "0.0.0.0:8080"
config_get metrics_listen_addr server metrics_listen_addr "127.0.0.1:9090"
config_get grpc_listen_addr server grpc_listen_addr "127.0.0.1:50443"
config_get_bool grpc_allow_insecure server grpc_allow_insecure 0
config_get log_level server log_level "info"
config_get log_format server log_format "text"
config_get_bool disable_check_updates server disable_check_updates 1
config_get ephemeral_timeout server ephemeral_node_inactivity_timeout "30m"
config_get_bool use_system_cert server use_system_cert 0
config_get tls_cert_path server tls_cert_path ""
config_get tls_key_path server tls_key_path ""

generate_selfsigned_cert() {
	local cert="/etc/headscale/tls.crt"
	local key="/etc/headscale/tls.key"
	[ -f "$cert" ] && [ -f "$key" ] && return 0

	mkdir -p /etc/headscale
	if command -v openssl >/dev/null 2>&1; then
		openssl req -x509 -nodes -days 3650 -newkey rsa:2048 -keyout "$key" -out "$cert" -subj "/CN=Headscale-Server/O=OpenWrt" 2>/dev/null
	elif command -v px5g >/dev/null 2>&1; then
		px5g selfsigned -pem -days 3650 -newkey rsa:2048 -keyout "$key" -out "$cert" -subj "/CN=Headscale-Server/O=OpenWrt" 2>/dev/null
	fi
}

ensure_pem_tls_pair() {
	local src_cert="$1"
	local src_key="$2"
	local out_cert="$CONF_DIR/tls.crt"
	local out_key="$CONF_DIR/tls.key"

	[ -f "$src_cert" ] && [ -f "$src_key" ] || return 1

	if grep -q "BEGIN CERTIFICATE" "$src_cert" 2>/dev/null && grep -q "BEGIN " "$src_key" 2>/dev/null; then
		tls_cert_path="$src_cert"
		tls_key_path="$src_key"
		return 0
	fi

	# OpenWrt uhttpd / px5g often stores DER binary certs; convert to PEM in tmpfs for Go crypto/tls
	if command -v openssl >/dev/null 2>&1; then
		if openssl x509 -inform DER -in "$src_cert" -out "$out_cert" 2>/dev/null && \
		   { openssl pkey -inform DER -in "$src_key" -out "$out_key" 2>/dev/null || \
		     openssl ec -inform DER -in "$src_key" -out "$out_key" 2>/dev/null || \
		     openssl rsa -inform DER -in "$src_key" -out "$out_key" 2>/dev/null; }; then
			chmod 600 "$out_key"
			tls_cert_path="$out_cert"
			tls_key_path="$out_key"
			return 0
		fi
		rm -f "$out_cert" "$out_key"
	fi
	return 1
}

# Auto-detect uhttpd/system certificates if requested or if paths empty but HTTPS configured
if [ "$use_system_cert" = "1" ] || ( echo "$server_url" | grep -q "^https://" && [ -z "$tls_cert_path" ] ); then
	if ensure_pem_tls_pair "/etc/uhttpd.crt" "/etc/uhttpd.key"; then
		:
	elif ensure_pem_tls_pair "/etc/ssl/uhttpd.crt" "/etc/ssl/uhttpd.key"; then
		:
	elif ensure_pem_tls_pair "/etc/nginx/conf.d/_lan.crt" "/etc/nginx/conf.d/_lan.key"; then
		:
	else
		generate_selfsigned_cert
		if [ -f "/etc/headscale/tls.crt" ] && [ -f "/etc/headscale/tls.key" ]; then
			tls_cert_path="/etc/headscale/tls.crt"
			tls_key_path="/etc/headscale/tls.key"
		fi
	fi
elif [ -n "$tls_cert_path" ] && [ -n "$tls_key_path" ]; then
	ensure_pem_tls_pair "$tls_cert_path" "$tls_key_path" || true
fi

# IP Prefixes
config_get v4 ip_prefixes v4 "100.64.0.0/10"
config_get v6 ip_prefixes v6 "fd7a:115c:a1e0::/48"
config_get allocation ip_prefixes allocation "sequential"

# DERP
config_get_bool derp_embedded derp embedded_enabled 0
config_get derp_region_id derp region_id "999"
config_get derp_region_code derp region_code "headscale"
config_get derp_region_name derp region_name "Headscale Embedded DERP"
config_get derp_stun_listen_addr derp stun_listen_addr "0.0.0.0:3478"
config_get_bool derp_verify_clients derp verify_clients 1
config_get_bool derp_auto_update derp auto_update_enabled 1
config_get derp_update_freq derp update_frequency "24h"

# Database & Storage Media Selection
config_get db_type database type "sqlite"
config_get storage_mode database storage_mode "auto"
config_get persist_sqlite_path database sqlite_path "/etc/headscale/db.sqlite"

case "$storage_mode" in
	auto|ram|direct) ;;
	*) storage_mode="auto" ;;
esac
[ -n "$persist_sqlite_path" ] || persist_sqlite_path="/etc/headscale/db.sqlite"

# Flush previous RAM DB if switching from ram -> direct (or path changed while RAM DB existed)
if [ -f "$STATE_FILE" ]; then
	PREV_MODE=""
	PREV_PERSIST=""
	PREV_RAM=""
	. "$STATE_FILE"
	PREV_MODE="$RUNTIME_MODE"
	PREV_PERSIST="$PERSIST_DB_STATE"
	PREV_RAM="$RUNTIME_DB"
	if [ "$PREV_MODE" = "ram" ] && [ -s "$PREV_RAM" ] && [ -n "$PREV_PERSIST" ]; then
		sync_ram_to_persist "$PREV_PERSIST" "$PREV_RAM"
	fi
fi

detect_storage_info "$persist_sqlite_path"
effective_mode=$(resolve_effective_mode "$storage_mode" "$DETECT_AUTO_MODE")

if [ "$effective_mode" = "ram" ]; then
	prepare_ram_db "$persist_sqlite_path" "$RAM_DB_FILE"
	sqlite_path="$RAM_DB_FILE"
else
	mkdir -p "$(dirname "$persist_sqlite_path")"
	rm -f "$RAM_DB_FILE" "${RAM_DB_FILE}-wal" "${RAM_DB_FILE}-shm" "${RAM_DB_FILE}.snap" 2>/dev/null
	sqlite_path="$persist_sqlite_path"
fi

cat << EOF > "$STATE_FILE"
RUNTIME_MODE='$effective_mode'
PERSIST_DB_STATE='$persist_sqlite_path'
RUNTIME_DB='$sqlite_path'
MEDIA_TYPE='$DETECT_MEDIA'
EOF

# Policy
config_get policy_mode policy mode "file"
config_get policy_path policy path "/etc/headscale/acl.hujson"

# DNS
config_get_bool magic_dns dns magic_dns 1
config_get base_domain dns base_domain "example.com"

# Start writing config.yaml
cat << EOF > "$CONF_FILE"
---
server_url: ${server_url}
listen_addr: ${listen_addr}
metrics_listen_addr: ${metrics_listen_addr}
grpc_listen_addr: ${grpc_listen_addr}
grpc_allow_insecure: $([ "$grpc_allow_insecure" = "1" ] && echo "true" || echo "false")

noise:
  private_key_path: /etc/headscale/noise_private.key

prefixes:
  v4: ${v4}
  v6: ${v6}
  allocation: ${allocation}

derp:
  server:
    enabled: $([ "$derp_embedded" = "1" ] && echo "true" || echo "false")
    region_id: ${derp_region_id}
    region_code: "${derp_region_code}"
    region_name: "${derp_region_name}"
    verify_clients: $([ "$derp_verify_clients" = "1" ] && echo "true" || echo "false")
    stun_listen_addr: "${derp_stun_listen_addr}"
    private_key_path: /etc/headscale/derp_server_private.key
    automatically_add_embedded_derp_region: true
  urls:
EOF

has_derp_urls=0
append_derp_url() {
	[ -n "$1" ] && { echo "    - $1" >> "$CONF_FILE"; has_derp_urls=1; }
}
config_list_foreach derp urls append_derp_url
[ "$has_derp_urls" = "0" ] && echo "    []" >> "$CONF_FILE"

cat << EOF >> "$CONF_FILE"
  paths: []
  auto_update_enabled: $([ "$derp_auto_update" = "1" ] && echo "true" || echo "false")
  update_frequency: ${derp_update_freq}

disable_check_updates: $([ "$disable_check_updates" = "1" ] && echo "true" || echo "false")

node:
  ephemeral:
    inactivity_timeout: ${ephemeral_timeout}

database:
  type: ${db_type}
  sqlite:
    path: ${sqlite_path}
    write_ahead_log: true
    wal_autocheckpoint: 1000

log:
  level: ${log_level}
  format: ${log_format}

policy:
  mode: ${policy_mode}
  path: ${policy_path}

dns:
  magic_dns: $([ "$magic_dns" = "1" ] && echo "true" || echo "false")
  base_domain: ${base_domain}
  nameservers:
    global:
EOF

has_nameservers=0
append_nameserver() {
	[ -n "$1" ] && { echo "      - $1" >> "$CONF_FILE"; has_nameservers=1; }
}
config_list_foreach dns nameservers append_nameserver
[ "$has_nameservers" = "0" ] && echo "      []" >> "$CONF_FILE"

cat << EOF >> "$CONF_FILE"
    split: {}
  search_domains:
EOF

has_search_domains=0
append_search_domain() {
	[ -n "$1" ] && { echo "    - $1" >> "$CONF_FILE"; has_search_domains=1; }
}
config_list_foreach dns search_domains append_search_domain
[ "$has_search_domains" = "0" ] && echo "    []" >> "$CONF_FILE"

cat << EOF >> "$CONF_FILE"
  extra_records: []

unix_socket: /var/run/headscale/headscale.sock
unix_socket_permission: "0770"

tls_cert_path: "${tls_cert_path}"
tls_key_path: "${tls_key_path}"
EOF

chmod 600 "$CONF_FILE"

# Create symlink for CLI tools only when missing or target differs (avoids flash writes on reload)
if [ "$(readlink /etc/headscale/config.yaml 2>/dev/null)" != "$CONF_FILE" ]; then
	ln -sf "$CONF_FILE" /etc/headscale/config.yaml
fi

exit 0
