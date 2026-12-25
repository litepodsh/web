#!/usr/bin/env bash
# litepod production installer.
#
# Self-contained: does not require a git clone. Pulls the prebuilt image
# (with an immutable tag resolved from litepod's version manifest), starts LibSQL + Caddy + the app
# via Podman Compose.
#
# Two flows, picked automatically:
#   - Run as your normal user (no sudo prefix): sets up ROOTLESS Podman for
#     yourself. This is the default/recommended path. Installs under ~/litepod.
#     Internally calls `sudo` only for the handful of steps that need root
#     (package install, enabling linger, starting your systemd user instance).
#   - Run as root (sudo bash / cloud-init): prompts to choose rootless
#     (default — targets $SUDO_USER, or LITEPOD_PODMAN_USER) or rootful.
#     Installs under /opt/litepod.
#
# Non-interactive root runs (no tty, e.g. piped through `sudo bash` in a
# provisioning script) default to rootless for $SUDO_USER; set LITEPOD_MODE=rootful
# or LITEPOD_MODE=rootless explicitly to skip the prompt.
#
# Usage:
#   curl -fsSL https://litepod.sh/install.sh | bash            # rootless (default)
#   curl -fsSL https://litepod.sh/install.sh | sudo bash       # prompts rootless/rootful
#   curl -fsSL https://litepod.sh/install.sh | sudo LITEPOD_MODE=rootful bash
#   curl -fsSL https://litepod.sh/install.sh | bash -s -- --next
#   curl -fsSL https://litepod.sh/install.sh | LITEPOD_REVERSE_SSH_HOST=panel.example.com bash
#   curl -fsSL https://litepod.sh/install.sh | bash -s -- --wipe
set -euo pipefail

print_install_intro() {
	if [[ -t 1 && "${TERM:-}" != dumb ]]; then
		# Fade from the favicon orange toward the dark UI accent.
		local color line
		while IFS='|' read -r color line; do
			if [[ -z "${NO_COLOR:-}" ]]; then
				printf '\e[38;2;%sm%s\e[0m\n' "${color}" "${line}"
			else
				printf '%s\n' "${line}"
			fi
		done <<'BANNER'
212;65;11|  ██╗    ██╗ ██████╗ █████╗ ████╗   ████╗  ████╗
218;70;14|  ██║    ██║ ╚═██╔═╝ ██╔══╝ ██╔██╗ ██╔═██╗ ██╔██╗
225;76;16|  ██║    ██║   ██║   ████╗  ████╔╝ ██║ ██║ ██║██║
231;81;19|  ██║    ██║   ██║   ██╔═╝  ██╔═╝  ██║ ██║ ██║██║
238;87;21|  █████╗ ██║   ██║   █████╗ ██║    ╚████╔╝ ████╔╝
244;92;24|  ╚════╝ ╚═╝   ╚═╝   ╚════╝ ╚═╝     ╚═══╝  ╚═══╝
BANNER
		printf '\n'
	fi
	printf 'Starting Litepod installation%s...\n\n' "${1:-}"
}

# Keep the progress UI here because each published installer runs standalone.
install_progress_start() {
	install_log_file="$(mktemp "${1}/litepod-install.XXXXXXXX")" || return 0
	install_step_number=0
	install_preview_pid=''
	install_active_title=''
	install_animate=false
	trap 'install_progress_exit "$?"' EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM

	[[ -t 1 && -t 2 && -n "${TERM:-}" && "${TERM}" != dumb && "${LITEPOD_INSTALL_VERBOSE:-}" != 1 ]] || return 0
	{ : </dev/tty; } 2>/dev/null || return 0
	local rows columns
	read -r rows columns < <(stty size </dev/tty) || return 0
	(( rows == 0 || rows >= 8 )) && (( columns == 0 || columns >= 54 )) || return 0
	# Let sudo ask for credentials before drawing a live step.
	if [[ "${as_root}" == false ]]; then
		sudo -v || return 0
	fi
	install_animate=true
	install_running_color='' install_done_color='' install_failed_color='' install_color_reset=''
	if [[ -z "${NO_COLOR:-}" ]]; then
		# Reverse uses the theme's own contrast. Success and error set both colors.
		install_running_color=$'\e[7m'
		install_done_color=$'\e[30;102m'
		install_failed_color=$'\e[97;41m'
		install_color_reset=$'\e[0m'
	fi
}

install_preview_lines() {
	local log="$1" width="$2" offset="${3:-0}" size count
	size="$(wc -c < "${log}")"
	count=$(( size - offset ))
	tail -c "$(( count > 8192 ? 8192 : count ))" -- "${log}" | tr '\r' '\n' | LC_ALL=C awk -v width="${width}" '
		{
			gsub(/\033\[[0-?]*[ -\/]*[@-~]/, "")
			gsub(/\t/, "    ")
			gsub(/[[:cntrl:]]/, "")
			if (length) lines[count++ % 5] = substr($0, 1, width)
		}
		END { for (i = (count > 5 ? count - 5 : 0); i < count; i++) print lines[i % 5] }
	'
}

install_step() {
	local title="$1"
	shift
	if [[ -z "${install_log_file:-}" ]]; then
		"$@"
		return
	fi

	local number="$(( ++install_step_number ))" heading
	printf '\n== %s ==\n' "${title}" >> "${install_log_file}"
	install_active_title="${title}"
	install_step_offset="$(wc -c < "${install_log_file}")"
	if [[ "${install_animate}" == false ]]; then
		printf '  [%s] %s\n' "${number}" "${title}"
		"$@" >> "${install_log_file}" 2>&1
		install_active_title=''
		return
	fi

	local -a frames
	case "${number}" in
		2) frames=(' < ' ' ^ ' ' > ' ' v ') ;;
		3) frames=(' + ' ' x ') ;;
		4) frames=(' o ' ' O ' ' @ ' ' O ') ;;
		5) frames=('>  ' ' > ' '  >' ' > ') ;;
		6) frames=('  #' ' ##' '###' '## ' '#  ') ;;
		*) frames=(' | ' ' / ' ' - ' ' \ ') ;;
	esac
	printf -v heading '  v [%s] %s  %s running' "${number}" "${title}" "${install_running_color}"
	printf '%s [%s] %s\n\n\n\n\n\n' "${heading}" "${frames[0]}" "${install_color_reset}"

	(
		local preview line frame rows columns frame_index=0
		while true; do
			sleep 0.2
			frame_index=$(( (frame_index + 1) % ${#frames[@]} ))
			read -r rows columns < <(stty size </dev/tty) || exit 0
			preview="$(install_preview_lines "${install_log_file}" "$(( ${columns:-0} > 4 ? columns - 4 : 76 ))" "${install_step_offset}")"
			printf -v frame '\e[6A\r\e[2K%s [%s] %s\n' "${heading}" "${frames[frame_index]}" "${install_color_reset}"
			for _ in 1 2 3 4 5; do
				IFS= read -r line || true
				frame+=$'\e[2K'"    ${line}"$'\n'
			done <<< "${preview}"
			printf '%s' "${frame}"
		done
	) 9<&- &
	install_preview_pid=$!

	# Run in the current shell so the step keeps its state and errexit semantics.
	"$@" >> "${install_log_file}" 2>&1

	install_close_preview
	install_active_title=''
	printf '  > [%s] %s  %s done %s\n' "${number}" "${title}" "${install_done_color}" "${install_color_reset}"
}

install_close_preview() {
	kill "${install_preview_pid}" 2>/dev/null || true
	wait "${install_preview_pid}" 2>/dev/null || true
	install_preview_pid=''
	printf '\e[6A\r\e[J'
}

install_progress_exit() {
	local status="$1"
	if [[ -n "${install_preview_pid}" ]]; then
		install_close_preview
		printf '  ! [%s] %s  %s failed %s (exit %s)\n' \
			"${install_step_number}" "${install_active_title}" "${install_failed_color}" "${install_color_reset}" "${status}" >&2
	fi
	if (( status != 0 )); then
		if [[ -n "${install_active_title}" ]]; then
			tail -c "+$(( install_step_offset + 1 ))" -- "${install_log_file}" | tail -n 12 >&2
		fi
		printf 'Installation log: %s\n' "${install_log_file}" >&2
	else
		printf '\nInstallation log: %s\n' "${install_log_file}"
	fi
}

install_ip_url() {
	local ip="$1"
	[[ "${ip}" == *:* ]] && ip="[${ip}]"
	printf 'http://%s' "${ip}"
}

# Inspect the exact release image without starting the Litepod API.
channel_image_migrations() {
	podman_user_run podman run --rm --network none --read-only --entrypoint /bin/sh "$1" -ec \
		'cd /app/migrations && sha256sum -- *.sql'
}

# SQLite's backup API includes committed WAL pages even while the API is running.
# Only the Podman user enters the volume; the installer owns the private snapshot.
channel_snapshot_database() {
	local -a snapshot_cmd=(python3)
	[[ "${podman_mode}" != rootless ]] || snapshot_cmd=(podman unshare python3)
	podman_user_run "${snapshot_cmd[@]}" - "$1" > "$2" <<'PY'
import pathlib, shutil, sqlite3, sys, tempfile
with tempfile.TemporaryDirectory() as tmp:
    path = pathlib.Path(tmp, "snapshot.db")
    source = sqlite3.connect(pathlib.Path(sys.argv[1]).resolve().as_uri() + "?mode=ro", uri=True)
    snapshot = sqlite3.connect(path)
    try:
        source.backup(snapshot)
    finally:
        snapshot.close()
        source.close()
    with path.open("rb") as stream:
        shutil.copyfileobj(stream, sys.stdout.buffer)
PY
}

# Return 2 only for a healthy Litepod database whose migration history cannot be
# verified for the destination. I/O, integrity and manifest errors return 1.
channel_database_check() {
	python3 - "$@" <<'PY'
import pathlib, re, sqlite3, sys

def manifest(path):
    entries = []
    for line in pathlib.Path(path).read_text().splitlines():
        match = re.fullmatch(r"([a-f0-9]{64})  ([A-Za-z0-9_.-]+\.sql)", line)
        if not match:
            raise ValueError("invalid migration checksum in " + path)
        entries.append((match[2], match[1]))
    if not entries or len(entries) != len(dict(entries)):
        raise ValueError("missing or duplicate migrations in " + path)
    return sorted(entries)

try:
    db = sqlite3.connect(pathlib.Path(sys.argv[1]).resolve().as_uri() + "?mode=ro", uri=True)
    if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
        raise ValueError("SQLite integrity check failed")
    applied = [row[0] for row in db.execute("SELECT name FROM _migrations ORDER BY name")]
    source, target = manifest(sys.argv[2]), manifest(sys.argv[3])
    if not applied or applied != [name for name, _ in source] or source != target[:len(source)]:
        sys.exit(2)
except (OSError, ValueError, sqlite3.Error) as exc:
    sys.exit("Cannot verify the Litepod database: " + str(exc))
PY
}

channel_database_report() {
	python3 - "$@" <<'PY'
import pathlib, sqlite3, sys
def open_db(path):
    return sqlite3.connect(pathlib.Path(path).resolve().as_uri() + "?mode=ro", uri=True)
current, before = map(open_db, sys.argv[1:])
for table, column in (("organizations", "name"), ("servers", "name"), ("projects", "name"),
                      ("environments", "name"), ("applications", "name"), ("application_domains", "host"),
                      ("application_managed_volumes", "podman_name"), ("scheduled_tasks", "name"),
                      ("git_providers", "name"), ("registry_credentials", "registry"),
                      ("notification_providers", "name"), ("secret_providers", "alias")):
    def rows(db):
        if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone():
            return {}
        return dict(db.execute(f"SELECT id, {column} FROM {table}"))
    old, new = rows(before), rows(current)
    for key in sorted(new.keys() - old.keys()):
        print(f"Review Next-created {table}: {ascii(new[key])} ({ascii(key)})")
PY
}

parse_channel() {
	case "$#:$*" in
	'0:') printf '%s\n' stable ;;
	'1:--stable') printf '%s\n' stable ;;
	'1:--next') printf '%s\n' next ;;
	'1:--wipe') printf '%s\n' stable ;;
	'2:--next --wipe'|'2:--wipe --next') printf '%s\n' next ;;
	'1:--help')
		printf '%s\n' 'Usage: bash install.sh [--next | --stable] [--wipe] [--domain DOMAIN]'
		return 0
		;;
	*)
		printf '%s\n' 'Usage: bash install.sh [--next | --stable] [--wipe] [--domain DOMAIN]' >&2
		return 1
		;;
	esac
}

parse_install_options() {
	install_channel_args=()
	install_domain_arg=''
	while [[ "$#" -gt 0 ]]; do
		if [[ "$1" == --domain ]]; then
			if [[ -n "${install_domain_arg}" || -z "${2:-}" || "$2" == -* ]]; then
				printf '%s\n' 'Pass --domain DOMAIN once, with a domain name.' >&2
				return 1
			fi
			install_domain_arg="$2"
			shift 2
		else
			install_channel_args+=("$1")
			shift
		fi
	done
}

has_wipe_flag() {
	[[ " $* " == *' --wipe '* ]]
}

can_change_channel() {
	case "$1:$2:$3" in
		stable:next:*|next:stable:false|stable:stable:*|next:next:*) return 0 ;;
		*) return 1 ;;
	esac
}

channel_prepare_compose() {
	# podman-compose 1.3 recreates dependencies even with --no-deps. Keep this
	# file beside the original so relative mounts and the project name resolve.
	cp -p "${compose_file}" "${api_compose}" || return 1
	python3 - "${compose_file}" > "${api_compose}" <<'PYTHON'
import sys, yaml
with open(sys.argv[1]) as stream:
    config = yaml.safe_load(stream)
app = config["services"]["app"]
if app.get("container_name") != "litepod-api":
    sys.exit("Expected the installer-managed litepod-api service")
app.pop("depends_on", None)
yaml.safe_dump(config, sys.stdout, sort_keys=False)
PYTHON
}

channel_check_container() {
	local details
	details="$(podman_user_run podman container inspect "$1")" || return 1
	python3 -c '
import json, os, sys
container = json.load(sys.stdin)[0]
mounts = {mount["Destination"]: mount for mount in container["Mounts"]}
data = mounts.get("/var/lib/litepod", {})
stack = mounts.get("/etc/litepod-stack", {})
if ("DATABASE_PATH=/var/lib/litepod/litepod.db" not in container["Config"]["Env"]
        or data.get("Type") != "volume" or data.get("Name") != "litepod_data"
        or stack.get("Type") != "bind"
        or os.path.realpath(stack["Source"]) != os.path.realpath(sys.argv[1])):
    sys.exit("The Litepod container does not use this installation directory and its standard database.")
' "${install_dir}" <<<"${details}"
}

channel_compose() {
	local expected="$1" container image
	# Compose gives inherited shell variables priority over the installation's .env.
	podman_user_run env -u LITEPOD_IMAGE_TAG -u LITEPOD_IMAGE_REPO -u LITEPOD_UPDATE_CHANNEL \
		podman-compose --env-file "${env_file}" -f "${api_compose}" up --no-start --no-deps --force-recreate app || return 1
	container="$(podman_user_run podman inspect --format '{{.Id}}' litepod-api)" || return 1
	image="$(podman_user_run podman inspect --format '{{.Image}}' "${container}")" || return 1
	if [[ "${image#sha256:}" != "${expected#sha256:}" ]]; then
		echo 'Compose selected an unverified image. Refusing to start it.' >&2
		podman_user_run podman rm "${container}" >&2 || true
		return 1
	fi
	channel_check_container "${container}" || return 1
	podman_user_run podman start "${container}"
}

channel_wait_api() {
	local expected="$1" image health n
	image="$(podman_user_run podman inspect --format '{{.Image}}' litepod-api)" || return 1
	[[ "${image#sha256:}" == "${expected#sha256:}" ]] || return 1
	for ((n=0; n<60; n++)); do
		if health="$(podman_user_run podman exec litepod-api curl -fsS --max-time 7 http://127.0.0.1:6001/health 2>/dev/null)" &&
			python3 -c 'import json, sys; sys.exit(json.load(sys.stdin).get("database") != "up")' <<<"${health}"; then
			return 0
		fi
		sleep 1
	done
	printf '%s\n' 'The selected Litepod API did not become healthy.' >&2
	return 1
}

channel_verified_image() {
	local point="$1" ref expected actual
	ref="$(cat "${point}/image")" || return 1
	expected="$(cat "${point}/image-id")" || return 1
	if ! actual="$(podman_user_run podman image inspect --format '{{.Id}}' "${ref}" 2>/dev/null)"; then
		podman_user_run podman pull "${ref}" >&2 || return 1
		actual="$(podman_user_run podman image inspect --format '{{.Id}}' "${ref}")" || return 1
	fi
	[[ "${actual#sha256:}" == "${expected#sha256:}" ]] || { echo "Image ${ref} differs from the recovery point." >&2; return 1; }
}

channel_point_checksums() {
	(cd "$1" && sha256sum data.tar image image-id migrations stack.env date storage)
}

channel_verify_point() {
	channel_point_checksums "$1" | cmp -s - "$1/SHA256SUMS" || { echo 'Incomplete or damaged recovery point.' >&2; return 1; }
	[[ "$(cat "$1/storage")" == "${graph_root}" ]] || { echo 'Use the same Podman account and mode that created this recovery point.' >&2; return 1; }
	channel_verified_image "$1"
}

channel_extract_db() {
	# Read just SQLite and its journal from the offline archive; preserve WAL pages.
	python3 - "$1" "$2" <<'PY'
import pathlib, shutil, sys, tarfile
dest = pathlib.Path(sys.argv[2])
with tarfile.open(sys.argv[1], "r:") as archive:
    for member in archive:
        name = member.name.removeprefix("./")
        if name in ("litepod.db", "litepod.db-wal", "litepod.db-journal"):
            if not member.isfile():
                sys.exit("Unexpected database entry in archive")
            with (dest / name).open("xb") as out:
                shutil.copyfileobj(archive.extractfile(member), out)
    archive.fileobj.seek(archive.offset)
    if archive.fileobj.read(1024) != bytes(1024):
        sys.exit("Truncated recovery archive")
if not (dest / "litepod.db").is_file():
    sys.exit("Recovery archive is missing litepod.db")
PY
}

channel_replace_data() {
	# Only the installer-owned control-plane volume. Podman refuses removal if
	# anything still has it mounted. An interrupted import can be retried.
	if ! podman_object_is_absent container litepod-api; then
		channel_check_container litepod-api || return 1
		podman_user_run podman rm -f litepod-api || return 1
	fi
	if ! podman_object_is_absent volume litepod_data; then
		podman_user_run podman volume rm litepod_data || return 1
	fi
	podman_user_run podman volume create litepod_data >/dev/null || return 1
	podman_user_run podman volume import litepod_data - < "$1/data.tar" || return 1
	local mount
	mount="$(podman_user_run podman volume inspect --format '{{.Mountpoint}}' litepod_data)" || return 1
	channel_snapshot_database "${mount}/litepod.db" "${scratch}/restored.db" || return 1
	channel_database_check "${scratch}/restored.db" "$1/migrations" "$1/migrations"
}

channel_install_env() {
	# Stage in the same filesystem and preserve ownership (also for sudo + rootless).
	cp -p "$1" "${scratch}/new.env" || return 1
	mv -f "${scratch}/new.env" "${env_file}"
}

channel_recover() {
	local point="${install_dir}/.channel-pending"
	printf 'Recovering %s from the interrupted switch.\n' "$(cat "${point}/image")" >&2
	channel_verify_point "${point}" || return 1
	channel_replace_data "${point}" || return 1
	channel_install_env "${point}/stack.env" || return 1
	channel_compose "$(cat "${point}/image-id")" || return 1
	channel_wait_api "$(cat "${point}/image-id")" || return 1
	unlink "${point}"
}

switch_channel() (
	set -eu -o pipefail
	cd "${install_dir}"
	umask 077
	local scratch point restore='' mount source_id source_ref source_tag source_repo target_ref target_id
	local status source_container api_compose graph_root was_running=false stopped=false
	scratch="$(mktemp -d "${install_dir}/.channel-work.XXXXXXXX")"
	api_compose="$(mktemp "${install_dir}/.channel-compose.XXXXXXXX")"
	trap 'code=$?; if [[ ${code} != 0 ]]; then
		if [[ -L "${install_dir}/.channel-pending" ]]; then
			echo "Run this installer again with the same account, directory and Podman mode to recover the previous channel." >&2
		elif [[ "${stopped}" == true && "${was_running}" == true ]]; then
			podman_user_run podman start "${source_container}" >&2 || echo "Restart litepod-api and retry." >&2
		fi
	fi; rm -rf -- "${scratch}"; unlink "${api_compose}"' EXIT
	channel_prepare_compose
	graph_root="$(podman_user_run podman info --format '{{.Store.GraphRoot}}')"
	[[ -n "${graph_root}" ]] || return 1
	if [[ -L "${install_dir}/.channel-pending" ]]; then
		channel_recover
		echo 'Recovered the previous installation. Repeat the channel command to try again.'
		return
	fi

	source_repo="$(sed -n 's/^LITEPOD_IMAGE_REPO=//p' "${env_file}")"
	source_repo="${source_repo:-docker.io/litepod/litepod}"
	source_tag="$(sed -n 's/^LITEPOD_IMAGE_TAG=//p' "${env_file}")"
	if [[ "${current_channel}" == stable ]]; then
		[[ "${source_tag}" =~ ${stable_tag_re} ]] || { echo 'Cannot identify the installed Stable release.' >&2; return 1; }
	else
		[[ "${source_tag}" =~ ${next_tag_re} ]] || { echo 'Cannot identify the installed Next release.' >&2; return 1; }
	fi
	source_ref="${source_repo}:${source_tag}"
	source_container="$(podman_user_run podman inspect --format '{{.Id}}' litepod-api)"
	source_id="$(podman_user_run podman inspect --format '{{.Image}}' "${source_container}")"
	if [[ "$(podman_user_run podman inspect --format '{{.State.Running}}' "${source_container}")" == true ]]; then was_running=true; fi
	channel_check_container "${source_container}"
	mount="$(podman_user_run podman volume inspect --format '{{.Mountpoint}}' litepod_data)"
	printf '%s\n' "${source_ref}" > "${scratch}/image"
	printf '%s\n' "${source_id}" > "${scratch}/image-id"
	channel_verified_image "${scratch}"
	channel_image_migrations "${source_id}" > "${scratch}/migrations"
	channel_snapshot_database "${mount}/litepod.db" "${scratch}/current.db"
	channel_database_check "${scratch}/current.db" "${scratch}/migrations" "${scratch}/migrations"

	target_ref=''
	if resolve_litepod_image_tag; then
		target_ref="${source_repo}:${litepod_image_tag}"
		# Release tags are immutable. An already downloaded image works offline.
		if ! podman_user_run podman image exists "${target_ref}" &&
			! podman_user_run podman pull "${target_ref}"; then
			target_ref=''
		fi
	fi
	if [[ -n "${target_ref}" ]] &&
		target_id="$(podman_user_run podman image inspect --format '{{.Id}}' "${target_ref}")" &&
		channel_image_migrations "${target_id}" > "${scratch}/target"; then
		if channel_database_check "${scratch}/current.db" "${scratch}/migrations" "${scratch}/target"; then :
		else
			status=$?
			[[ "${status}" == 2 ]] || return 1
			target_ref=''
		fi
	else
		target_ref=''
	fi
	if [[ -z "${target_ref}" ]]; then
		[[ "${requested_channel}" == stable ]] || { echo 'Next is unavailable or its migrations differ from Stable.' >&2; return 1; }
		restore="${install_dir}/.channel-stable"
		if [[ ! -L "${restore}" ]] || ! channel_verify_point "${restore}"; then
			echo 'Cannot verify Stable compatibility or a usable pre-Next recovery point. Next is unchanged.' >&2
			return 1
		fi
		mkdir "${scratch}/before"
		channel_extract_db "${restore}/data.tar" "${scratch}/before"
		channel_database_check "${scratch}/before/litepod.db" "${restore}/migrations" "${restore}/migrations"
		target_ref="$(cat "${restore}/image")"
		target_id="$(cat "${restore}/image-id")"
		litepod_image_tag="${target_ref##*:}"
		[[ "${litepod_image_tag}" =~ ${stable_tag_re} && "${target_ref%:*}" == "${source_repo}" ]] || { echo 'Invalid Stable recovery release.' >&2; return 1; }
		cp "${restore}/migrations" "${scratch}/target"
		if channel_database_check "${scratch}/current.db" "${scratch}/migrations" "${scratch}/target"; then
			echo "The recorded Stable release ${target_ref} can keep the current database."
			restore=''
		else
			[[ "$?" == 2 ]] || return 1
		fi
	fi
	if [[ -n "${restore}" ]]; then
		printf 'Restore %s from %s? Litepod settings, secrets, apps, domains and deployment history will revert to that date. Workload containers and application volumes stay on disk. Review Next-created resources after restoring.\n' "${target_ref}" "$(cat "${restore}/date")" >&2
		channel_database_report "${scratch}/current.db" "${scratch}/before/litepod.db"
		echo 'Type RESTORE to confirm:' >&2
		read_confirmation ''
		[[ "${REPLY}" == RESTORE ]] || { echo 'Restore cancelled.' >&2; return 1; }
	fi

	stopped=true
	podman_user_run podman stop "${source_container}"
	[[ "$(podman_user_run podman inspect --format '{{.Id}}' litepod-api)" == "${source_container}" ]] || { echo 'API changed during preflight; retry.' >&2; return 1; }
	point="$(mktemp -d "${install_dir}/.channel-point.XXXXXXXX")"
	cp "${scratch}/"{image,image-id,migrations} "${point}/"
	cp -p "${env_file}" "${point}/stack.env"
	date -u +%Y-%m-%dT%H:%M:%SZ > "${point}/date"
	printf '%s\n' "${graph_root}" > "${point}/storage"
	podman_user_run podman volume export litepod_data > "${point}/data.tar"
	mkdir "${scratch}/offline"
	channel_extract_db "${point}/data.tar" "${scratch}/offline"
	channel_database_check "${scratch}/offline/litepod.db" "${point}/migrations" "${point}/migrations"
	if [[ -z "${restore}" ]]; then
		channel_database_check "${scratch}/offline/litepod.db" "${point}/migrations" "${scratch}/target"
	fi
	channel_point_checksums "${point}" > "${point}/SHA256SUMS"
	channel_verify_point "${point}"
	ln -s "${point}" "${install_dir}/.channel-pending"
	if [[ "${current_channel}" == stable ]]; then
		ln -s "${point}" "${scratch}/stable"
		python3 -c 'import os, sys; os.replace(*sys.argv[1:])' "${scratch}/stable" "${install_dir}/.channel-stable"
	fi
	if [[ -n "${restore}" ]]; then
		channel_replace_data "${restore}"
		channel_install_env "${restore}/stack.env"
	else
		cp -p "${point}/stack.env" "${scratch}/selected.env"
		# Both values come from validated manifest tags or the two known channels.
		sed '/^LITEPOD_IMAGE_TAG=/d; /^LITEPOD_UPDATE_CHANNEL=/d' "${point}/stack.env" > "${scratch}/selected.env"
		printf '\nLITEPOD_IMAGE_TAG=%s\nLITEPOD_UPDATE_CHANNEL=%s\n' "${litepod_image_tag}" "${requested_channel}" >> "${scratch}/selected.env"
		channel_install_env "${scratch}/selected.env"
	fi
	channel_compose "${target_id}"
	channel_wait_api "${target_id}"
	unlink "${install_dir}/.channel-pending"
	printf 'Litepod is healthy on %s (%s). Recovery point: %s\n' "${requested_channel}" "${target_ref}" "${point}"
)

confirm_channel_wipe() {
	local current_channel="$1" requested_channel="$2" wipe_function="${3:-wipe_channel_installation}" input_source="${4:-}" confirmation expected

	printf '%s\n' 'This permanently deletes the litepod installation, all Podman volumes, database, deployed applications, secrets, domains, and certificates. No backup is made.' >&2
	printf 'Are you sure you want to continue? [y/N]: ' >&2
	read_confirmation "${input_source}"
	if [[ ! "${REPLY}" =~ ^[Yy]([Ee][Ss])?$ ]]; then
		printf '%s\n' 'Wipe cancelled; nothing was changed.' >&2
		return 1
	fi
	printf 'Type WIPE %s TO INSTALL %s to continue: ' "${current_channel}" "${requested_channel}" >&2
	expected="WIPE ${current_channel} TO INSTALL ${requested_channel}"
	read_confirmation "${input_source}"
	confirmation="${REPLY}"
	if [[ "${confirmation}" != "${expected}" ]]; then
		printf '%s\n' 'Channel change cancelled; nothing was changed.' >&2
		return 1
	fi

	"${wipe_function}"
}

read_confirmation() {
	local input_source="$1"
	if [[ "${input_source}" == stdin ]]; then
		IFS= read -r REPLY || REPLY=''
	elif { [[ -r /dev/tty ]] && : < /dev/tty; } 2>/dev/null; then
		if ! IFS= read -r REPLY < /dev/tty; then
			IFS= read -r REPLY || REPLY=''
		fi
	else
		IFS= read -r REPLY || REPLY=''
	fi
}

resolve_then_confirm_channel_wipe() {
	local current_channel="$1" requested_channel="$2" resolve_function="$3" wipe_function="$4" input_source="${5:-}"

	if ! "${resolve_function}"; then
		return 1
	fi
	confirm_channel_wipe "${current_channel}" "${requested_channel}" "${wipe_function}" "${input_source}"
}

# Older distro units start only restart-policy=always. Do not "fix" that by
# starting every unless-stopped container: it would revive intentional stops.
warn_unless_stopped_boot_support() {
	local exec_start="$1"
	if [[ "${exec_start}" != *should-start-on-boot=true* ]]; then
		printf '%s\n' 'Warning: podman-restart.service does not advertise should-start-on-boot=true.' \
			'Apps using unless-stopped may remain stopped after a host reboot.' \
			'Upgrade Podman and its systemd units to a release with boot-policy support; container restart policies were not changed.' >&2
	fi
	return 0
}

# pasta releases before 2026-05-07 keep dead connections forever, and a new connection that
# reuses one of their ports gets no answer (https://bugs.passt.top/show_bug.cgi?id=179).
# Takes the helper rootless Podman uses and its version, as `podman info` prints them.
warn_outdated_pasta() {
	local network="${1%%$'\n'*}"
	[[ "${network}" == 'pasta '* ]] || return 0
	[[ "${network}" =~ (20[0-9]{2})[_.-]?([0-9]{2})[_.-]?([0-9]{2}) ]] || return 0
	if (( 10#${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]} < 20260507 )); then
		printf '%s\n' "Warning: this server's pasta (package passt) is older than 2026-05-07 and keeps dead connections forever." \
			'After some days, containers start to time out at random when they call a domain on this same server (Git clones, webhooks, monitors).' \
			'Install a newer passt package and reboot. If this release of the distribution has none, a newer one does: Ubuntu 26.10 and Debian 13 backports ship it.' >&2
	fi
	return 0
}

should_run_installer_main() {
	local script_source="$1" argv_zero="$2"
	[[ -z "${script_source}" || "${script_source}" == "${argv_zero}" ]]
}

select_manifest_url() {
	local target_env_file="$1" existing=''
	if [[ -f "${target_env_file}" ]]; then
		existing="$(sed -n 's/^LITEPOD_VERSION_MANIFEST_URL=//p' "${target_env_file}" | head -n 1)"
	fi
	printf '%s\n' "${LITEPOD_VERSION_MANIFEST_URL:-${existing:-https://litepod.sh/version.json}}"
}

podman_object_is_absent() {
	local kind="$1" name="$2" status

	if podman_user_run podman "${kind}" exists "${name}"; then
		return 1
	else
		status=$?
	fi
	# `podman <kind> exists` reserves status 1 for a verified absence. Any
	# other failure means we could not prove the destructive cleanup finished.
	[[ "${status}" -eq 1 ]]
}

compose_stack_is_absent() {
	local name
    for name in litepod-caddy litepod-dragonfly litepod-api; do
		podman_object_is_absent container "${name}" || return 1
	done
    for name in litepod_caddy_data litepod_caddy_config; do
		podman_object_is_absent volume "${name}" || return 1
	done
}

cleanup_compose_stack() {
	if podman_user_run podman-compose -f "${compose_file}" down -v --remove-orphans; then
		return 0
	fi
	if compose_stack_is_absent; then
		printf '%s\n' 'Compose cleanup reported an error, but all managed containers and volumes are verified absent.' >&2
		return 0
	fi
	printf '%s\n' 'Compose cleanup failed and managed resources may remain; refusing to delete the installation directory.' >&2
	return 1
}

remove_litepod_data_volume() {
	if podman_user_run podman volume rm -f litepod_data; then
		return 0
	fi
	if podman_object_is_absent volume litepod_data; then
		printf '%s\n' 'litepod_data was already absent.' >&2
		return 0
	fi
	printf '%s\n' 'Could not remove or verify absence of litepod_data; refusing to delete the installation directory.' >&2
	return 1
}

cleanup_deployed_workloads() {
	local seeds members mounts all_volumes project name volume remaining
	local -a containers=() volumes=()

	if ! seeds="$(podman_user_run podman ps -a --filter network=litepod-network --format '{{.Names}}')"; then
		printf '%s\n' 'Could not list litepod workload containers; refusing to continue the wipe.' >&2
		return 1
	fi
	while IFS= read -r name; do
		[[ -n "${name}" ]] && containers+=("${name}")
	done <<< "${seeds}"

	# Compose applications can have private sidecars that are not attached to
	# litepod-network. Expand every discovered public service to its whole
	# Compose project before removing anything.
	for name in "${containers[@]}"; do
		for label in com.docker.compose.project io.podman.compose.project; do
			if ! project="$(podman_user_run podman inspect --format "{{with .Config.Labels}}{{index . \"${label}\"}}{{end}}" "${name}")"; then
				printf '%s\n' "Could not inspect workload container ${name}; refusing to continue the wipe." >&2
				return 1
			fi
			[[ -z "${project}" || "${project}" == '<no value>' ]] && continue
			if ! members="$(podman_user_run podman ps -a --filter "label=${label}=${project}" --format '{{.Names}}')"; then
				printf '%s\n' "Could not list Compose project ${project}; refusing to continue the wipe." >&2
				return 1
			fi
			while IFS= read -r member; do
				[[ -n "${member}" ]] && containers+=("${member}")
			done <<< "${members}"
		done
	done

	# Capture named volumes before deleting their containers.
	for name in "${containers[@]}"; do
		if podman_object_is_absent container "${name}"; then
			continue
		fi
		if ! mounts="$(podman_user_run podman inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{println .Name}}{{end}}{{end}}' "${name}")"; then
			printf '%s\n' "Could not inspect volumes for workload container ${name}; refusing to continue the wipe." >&2
			return 1
		fi
		while IFS= read -r volume; do
			[[ -n "${volume}" ]] && volumes+=("${volume}")
		done <<< "${mounts}"
	done

	# Include detached litepod managed volumes and orphaned application Compose
	# volumes. Application Compose projects always use the `*-compose` suffix.
	if ! all_volumes="$(podman_user_run podman volume ls --format '{{.Name}}')"; then
		printf '%s\n' 'Could not list litepod workload volumes; refusing to continue the wipe.' >&2
		return 1
	fi
	while IFS= read -r volume; do
		[[ -z "${volume}" ]] && continue
		if [[ "${volume}" == litepod-managed-* ]]; then
			volumes+=("${volume}")
			continue
		fi
		project=''
		for label in com.docker.compose.project io.podman.compose.project; do
			if ! project="$(podman_user_run podman volume inspect --format "{{with .Labels}}{{index . \"${label}\"}}{{end}}" "${volume}")"; then
				printf '%s\n' "Could not inspect volume ${volume}; refusing to continue the wipe." >&2
				return 1
			fi
			[[ -n "${project}" && "${project}" != '<no value>' ]] && break
		done
		[[ "${project}" == *-compose ]] && volumes+=("${volume}")
	done <<< "${all_volumes}"

	for name in "${containers[@]}"; do
		if podman_user_run podman rm -f -v "${name}"; then
			continue
		fi
		if ! podman_object_is_absent container "${name}"; then
			printf '%s\n' "Could not remove workload container ${name}; refusing to continue the wipe." >&2
			return 1
		fi
	done
	for volume in "${volumes[@]}"; do
		if podman_user_run podman volume rm -f "${volume}"; then
			continue
		fi
		if ! podman_object_is_absent volume "${volume}"; then
			printf '%s\n' "Could not remove workload volume ${volume}; refusing to continue the wipe." >&2
			return 1
		fi
	done

	if ! remaining="$(podman_user_run podman ps -a --filter network=litepod-network --format '{{.Names}}')"; then
		printf '%s\n' 'Could not verify workload container cleanup; refusing to continue the wipe.' >&2
		return 1
	fi
	if [[ -n "${remaining}" ]]; then
		printf '%s\n' "Workload containers remain after cleanup: ${remaining}" >&2
		return 1
	fi
	if ! all_volumes="$(podman_user_run podman volume ls --format '{{.Name}}')"; then
		printf '%s\n' 'Could not verify workload volume cleanup; refusing to continue the wipe.' >&2
		return 1
	fi
	while IFS= read -r volume; do
		[[ -z "${volume}" ]] && continue
		if [[ "${volume}" == litepod-managed-* ]]; then
			printf '%s\n' "litepod managed volume remains after cleanup: ${volume}" >&2
			return 1
		fi
		project=''
		for label in com.docker.compose.project io.podman.compose.project; do
			if ! project="$(podman_user_run podman volume inspect --format "{{with .Labels}}{{index . \"${label}\"}}{{end}}" "${volume}")"; then
				printf '%s\n' "Could not verify volume ${volume}; refusing to continue the wipe." >&2
				return 1
			fi
			[[ -n "${project}" && "${project}" != '<no value>' ]] && break
		done
		if [[ "${project}" == *-compose ]]; then
			printf '%s\n' "litepod Compose volume remains after cleanup: ${volume}" >&2
			return 1
		fi
	done <<< "${all_volumes}"
}

read_install_https_domain() {
	local domain="${LITEPOD_HTTPS_DOMAIN:-}"
	if [[ -z "${LITEPOD_HTTPS_DOMAIN+x}" ]] && { : </dev/tty; } 2>/dev/null; then
		printf 'Domain for automatic HTTPS (Enter to skip): ' >&2
		IFS= read -r domain </dev/tty || return 1
	fi
	[[ -n "${domain}" ]] || return 0
	python3 - "${domain}" "$1" <<'PY'
import ipaddress
import re
import socket
import subprocess
import sys

domain = sys.argv[1].strip().lower()
if domain.endswith("."):
    domain = domain[:-1]
label = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
labels = domain.split(".")
if len(domain) > 253 or len(labels) < 2 or labels[-1].isdigit() or not all(re.fullmatch(label, part) for part in labels):
    sys.exit("Enter a domain name without a scheme, port, or path.")
try:
    addresses = {ipaddress.ip_address(info[4][0]) for info in socket.getaddrinfo(domain, 443, type=socket.SOCK_STREAM)}
except socket.gaierror:
    sys.exit(f"{domain} does not resolve. Set its DNS records and rerun the installer.")
expected = {ipaddress.ip_address(sys.argv[2])}
if any(address.version == 6 for address in addresses - expected):
    probe = subprocess.run(["curl", "-fsS6", "--max-time", "5", "https://api64.ipify.org"], capture_output=True, text=True)
    if probe.returncode == 0:
        expected.add(ipaddress.ip_address(probe.stdout.strip()))
if not addresses or not addresses <= expected:
    sys.exit(f"{domain} resolves to {', '.join(map(str, sorted(addresses, key=str)))}, which does not match this server. Check its A and AAAA records.")
print(domain)
PY
}

write_install_https_config() {
	# Keep the managed IDs and listener names used by API route reconciliation.
	python3 - "$1" "$2" <<'PY'
import json
import sys

domain, sockets = sys.argv[1:]
host = [{"host": [domain]}]
not_found = {"handle": [{"handler": "static_response", "status_code": 404}]}
https = {
    "listen": [":443"],
    "automatic_https": {"disable_redirects": True},
    "tls_connection_policies": [{"match": {"sni": [domain]}}],
    "routes": [{
        "@id": "litepod-server-domain",
        "match": host,
        "handle": [{"handler": "reverse_proxy", "upstreams": [{"dial": "litepod-api:6001"}]}],
        "terminal": True,
    }, not_found],
}
http = {
    "listen": [":80"],
    "automatic_https": {"disable": True},
    "routes": [{
        "match": host,
        "handle": [{
            "handler": "static_response",
            "status_code": 308,
            "headers": {"Location": ["https://{http.request.host}{http.request.uri}"]},
        }],
        "terminal": True,
    }, not_found],
}
if sockets == "true":
    https.update(listen=["fd/4", "fdgram/5"], listen_protocols=[["h1", "h2"], ["h3"]])
    http.update(listen=["fd/3"], listen_protocols=[["h1", "h2"]])
print(json.dumps({
    "admin": {"listen": "unix//run/caddy-admin/admin.sock"},
    "apps": {
        "http": {"servers": {"srv0": https, "litepod_http": http}},
        "tls": {"automation": {"policies": [{
            "@id": "litepod-server-domain-tls",
            "subjects": [domain],
        }]}},
    },
}))
PY
}

wait_for_install_https() {
	local domain="$1" health deadline=$((SECONDS + 120))
	while (( SECONDS < deadline )); do
		if health="$(curl -fsS --noproxy '*' --max-time 5 --resolve "${domain}:443:127.0.0.1" "https://${domain}/health" 2>/dev/null)" &&
			python3 -c 'import json, sys; health = json.load(sys.stdin); sys.exit(health.get("database") != "up" or health.get("caddy") != "up")' <<<"${health}"; then
			return 0
		fi
		sleep 2
	done
	printf '%s\n' "HTTPS is not ready for ${domain}. Check its DNS, inbound TCP ports 80/443, and Caddy logs, then rerun the installer." >&2
	return 1
}

main() {
parse_install_options "$@" || return 1
set -- "${install_channel_args[@]}"
if [[ "$#" -eq 1 && "$1" == --help ]]; then
	parse_channel --help
	return 0
fi

if [[ "$(uname -s)" == "FreeBSD" ]]; then
	printf '%s\n' "On FreeBSD use the FreeBSD installer: fetch -o - https://litepod.sh/install-freebsd.sh | sh" >&2
	exit 1
fi
if [[ "$(uname -s)" == "OpenBSD" ]]; then
	printf '%s\n' "On OpenBSD use the OpenBSD installer: ftp -o - https://litepod.sh/install-openbsd.sh | sh" >&2
	exit 1
fi
if [[ "$(uname -s)" != "Linux" ]]; then
	printf '%s\n' "This installer requires Linux." >&2
	exit 1
fi

# Arrow-key menu, pure bash (no dialog/whiptail/fzf needed). Prints "$@" as a
# list, Up/Down to move, Enter to confirm; sets $menu_selected to the chosen
# string. Reads/writes /dev/tty directly since stdin is the piped script.
menu_select() {
	local -a options=("$@")
	local n=${#options[@]} selected=0 i key rest

	draw() {
		for ((i = 0; i < n; i++)); do
			printf '\e[2K' > /dev/tty
			if [[ ${i} -eq ${selected} ]]; then
				printf '  \e[7m %s \e[0m\n' "${options[$i]}" > /dev/tty
			else
				printf '    %s\n' "${options[$i]}" > /dev/tty
			fi
		done
	}

	draw
	while true; do
		IFS= read -rsn1 key < /dev/tty
		if [[ "${key}" == $'\x1b' ]]; then
			IFS= read -rsn2 -t 0.1 rest < /dev/tty || true
			case "${rest}" in
			'[A') (( selected = (selected - 1 + n) % n )) ;;
			'[B') (( selected = (selected + 1) % n )) ;;
			esac
		elif [[ -z "${key}" ]]; then
			break
		fi
		printf '\e[%dA' "${n}" > /dev/tty
		draw
	done
	menu_selected="${options[$selected]}"
}

# ── Mode selection ──────────────────────────────────────────────────────────
# podman_mode: rootless | rootful
# podman_user: only set for rootless (the user Podman runs as)
# as_root:     true if this script itself is running as EUID 0

# Alpine Linux has no systemd, so no Quadlet, socket activation or user lingering:
# only rootful Podman under OpenRC is supported there.
is_alpine() {
	[[ -r /etc/os-release ]] && grep -qE '^ID="?alpine"?$' /etc/os-release
}

requested_channel="$(parse_channel "$@")"
print_install_intro
allow_wipe=false
has_wipe_flag "$@" && allow_wipe=true

if [[ "${EUID}" -eq 0 ]]; then
	as_root=true

	mode="${LITEPOD_MODE:-}"
	podman_user="${LITEPOD_PODMAN_USER:-${SUDO_USER:-}}"
	[[ "${podman_user}" == root ]] && podman_user=""

	if is_alpine; then
		if [[ -n "${mode}" && "${mode}" != rootful ]]; then
			printf '%s\n' "Alpine Linux supports rootful Podman only; ignoring LITEPOD_MODE=${mode}." >&2
		fi
		mode=rootful
	fi

	if [[ -z "${mode}" && -r /dev/tty ]]; then
		default_user="${podman_user:-$(logname 2>/dev/null || true)}"
		printf '%s\n' "Install Podman as:" > /dev/tty
		menu_select "rootless (recommended)" "rootful"
		printf '\n' > /dev/tty
		if [[ "${menu_selected}" == rootful ]]; then
			mode=rootful
		else
			mode=rootless
			if [[ -z "${podman_user}" ]]; then
				read -r -p "Podman user [${default_user}]: " typed_user < /dev/tty || true
				podman_user="${typed_user:-${default_user}}"
			fi
		fi
	fi

	mode="${mode:-rootless}"
	if [[ "${mode}" == rootless && -z "${podman_user}" ]]; then
		printf '%s\n' "No target user for rootless Podman (no \$SUDO_USER, no tty to ask)." >&2
		printf '%s\n' "Set LITEPOD_PODMAN_USER=<user>, or LITEPOD_MODE=rootful for rootful Podman." >&2
		exit 1
	fi
	if [[ "${mode}" == rootless ]] && ! id "${podman_user}" >/dev/null 2>&1; then
		printf '%s\n' "Podman user ${podman_user} does not exist." >&2
		exit 1
	fi
	podman_mode="${mode}"
	install_dir="${LITEPOD_INSTALL_DIR:-/opt/litepod}"
else
	if is_alpine; then
		printf '%s\n' "Alpine Linux needs rootful Podman, so run this installer as root (Alpine has no sudo by default):" >&2
		printf '%s\n' "  su -c 'curl -fsSL https://litepod.sh/install.sh | bash'" >&2
		exit 1
	fi
	as_root=false
	podman_mode=rootless
	podman_user="$(id -un)"
	install_dir="${LITEPOD_INSTALL_DIR:-${HOME}/litepod}"
fi

env_file="${install_dir}/.env"
compose_file="${install_dir}/podman-compose-prod.yml"

# Versions come only from the manifest, read once here; everything below uses these
# variables (litepod_image_tag, caddy_image_tag, dragonfly_image_tag).
litepod_version_manifest_url="$(select_manifest_url "${env_file}")"
stable_tag_re='^v[0-9]+\.[0-9]+\.[0-9]+$'
# Next serves the Stable release until a newer -next.N is published.
next_tag_re='^v[0-9]+\.[0-9]+\.[0-9]+(-next\.[0-9]+)?$'
core_tag_re='^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$'

validate_core_tag() {
	local name="$1" tag="$2"
	if [[ -z "${tag}" || "${tag}" == latest || ! "${tag}" =~ ${core_tag_re} ]]; then
		printf 'Version manifest returned an invalid %s tag: %s\n' "${name}" "${tag}" >&2
		return 1
	fi
}

resolve_litepod_image_tag() {
	local manifest_json resolved

	if ! manifest_json="$(curl -fsS --max-time 15 "${litepod_version_manifest_url}")"; then
		# The manifest is the only source of the versions to pin: no stale copy lives here.
		printf '%s\n' "Could not download litepod version manifest: ${litepod_version_manifest_url}" >&2
		printf '%s\n' 'Check the connection (or set LITEPOD_VERSION_MANIFEST_URL) and run the installer again.' >&2
		return 1
	fi
	if ! command -v python3 >/dev/null 2>&1; then
		printf '%s\n' 'python3 is required to read the litepod version manifest.' >&2
		return 1
	fi
	if ! resolved="$(printf '%s' "${manifest_json}" | REQUESTED_CHANNEL="${requested_channel}" python3 -c '
import json, os, sys
manifest = json.load(sys.stdin)
entry = manifest.get("channels", {}).get(os.environ["REQUESTED_CHANNEL"], {})
if not isinstance(entry, dict):
    entry = {}
def tag(name):
    value = entry.get(name, {})
    return value.get("tag", "") if isinstance(value, dict) else ""
print("\t".join((str(entry.get("version", "")), tag("caddy"), tag("dragonfly"))))
')"; then
		printf '%s\n' 'Version manifest is not valid JSON.' >&2
		return 1
	fi
	IFS=$'\t' read -r litepod_image_tag caddy_image_tag dragonfly_image_tag <<< "${resolved}"
	if [[ -z "${litepod_image_tag}" ]]; then
		printf '%s\n' "Version manifest does not contain a ${requested_channel} channel version." >&2
		return 1
	fi
	if [[ "${requested_channel}" == stable && ! "${litepod_image_tag}" =~ ${stable_tag_re} ]] || \
	   [[ "${requested_channel}" == next && ! "${litepod_image_tag}" =~ ${next_tag_re} ]]; then
		printf '%s\n' "Version manifest returned an invalid ${requested_channel} tag: ${litepod_image_tag}" >&2
		return 1
	fi
	validate_core_tag caddy "${caddy_image_tag}" || return 1
	validate_core_tag dragonfly "${dragonfly_image_tag}" || return 1
	return 0
}


# Run helpers without passing the installer lock to Podman and service daemons.
# Runs a command as root: directly if we're already root, via sudo otherwise.
as_root_run() {
	if [[ "${as_root}" == true ]]; then
		"$@"
	else
		sudo "$@"
	fi
} 9<&-

# Runs a Podman/Compose command as podman_user with its rootless env, or
# directly when this script is already running as that user.
podman_user_run() {
	if [[ "${as_root}" == true && "${podman_mode}" == rootless ]]; then
		local uid
		uid="$(id -u "${podman_user}")"
		runuser -u "${podman_user}" -- env \
			XDG_RUNTIME_DIR="/run/user/${uid}" \
			DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
			"$@"
	else
		"$@"
	fi
} 9<&-

wipe_channel_installation() {
	if [[ "${install_dir}" != /opt/litepod && "${install_dir}" != */litepod ]]; then
		printf '%s\n' "Refusing to delete unexpected installation directory: ${install_dir}" >&2
		return 1
	fi

	cleanup_compose_stack
	cleanup_deployed_workloads
	remove_litepod_data_volume
	if [[ "${podman_mode}" == rootless ]]; then
		podman_user_run systemctl --user disable --now litepod-stack.service || true
	fi
	rm -rf -- "${install_dir}"
}

# Rootless Podman publishes 80/443 through rootlessport, which hides the visitor's
# address: Caddy sees the bridge IP, so analytics (Umami) can't resolve countries.
# A systemd socket owns 80/443 on the host and hands them to Caddy as fd/3 and
# fd/4, so Caddy sees the real client address and still sits on litepod-network.
caddy_socket_activation_supported() {
	local version
	[[ "${podman_mode}" == rootless ]] || return 1
	version="$(podman_user_run podman version --format '{{.Client.Version}}' 2>/dev/null || true)"
	[[ "${version}" =~ ^([0-9]+)\.([0-9]+) ]] || return 1
	(( BASH_REMATCH[1] > 4 || (BASH_REMATCH[1] == 4 && BASH_REMATCH[2] >= 4) )) || return 1
	# Quadlet is a podman-user-generator for systemd; older packages ship without it.
	[[ -n "$(find /usr/lib /usr/libexec /lib -maxdepth 4 -name podman-user-generator 2>/dev/null | head -n 1)" ]]
}

# Writes stdin to a file owned by the rootless user.
install_user_file() {
	local dest="$1" tmp
	tmp="$(mktemp)"
	cat > "${tmp}"
	as_root_run chown "${podman_user}:${podman_user}" "${tmp}"
	podman_user_run install -d -m 0755 "$(dirname "${dest}")"
	podman_user_run install -m 0644 "${tmp}" "${dest}"
	rm -f "${tmp}"
}

# pasta hands rootless containers the host's own public IP, so a container calling an
# app on this server by its domain connects to itself and is refused. A private address
# sends that traffic out through pasta to Caddy; host.containers.internal moves to the
# gateway, mapped to the host. Podman reads the drop-in when the rootless network
# namespace is created (first container after a reboot or a full stop); a later file
# such as 99-local.conf overrides it.
configure_rootless_network() {
	local user_home dropin
	user_home="$(getent passwd "${podman_user}" | cut -d: -f6)"
	if [[ -z "${user_home}" ]]; then
		printf '%s\n' "Could not determine home directory for rootless Podman user ${podman_user}." >&2
		return 1
	fi
	dropin="${user_home}/.config/containers/containers.conf.d/50-litepod-network.conf"
	install_user_file "${dropin}" <<'EOF'
# Managed by litepod: the installer and server Setup/Repair rewrite this file.
# Override in a later drop-in (e.g. 99-local.conf) instead of editing it.
[containers]
host_containers_internal_ip = "10.0.2.2"

[network]
pasta_options = ["-a", "10.0.2.0", "-n", "24", "-g", "10.0.2.2", "--dns-forward", "10.0.2.3", "--map-host-loopback", "10.0.2.2"]
EOF
	if pgrep -u "${podman_user}" -x pasta >/dev/null 2>&1 \
		&& ! pgrep -u "${podman_user}" -f 'pasta.*-a 10\.0\.2\.0 ' >/dev/null 2>&1; then
		printf '%s\n' "Rootless network settings are written to ${dropin}; running containers pick them up after the next reboot."
	fi
}

# Moves an existing install's Caddy admin API from TCP 2019 to the shared unix socket.
# Caddy starts with --resume, so its saved config wins over the rewritten Caddyfile.
migrate_caddy_admin_socket() {
	local config_dir autosave
	config_dir="$(podman_user_run podman volume inspect litepod_caddy_config --format '{{.Mountpoint}}' 2>/dev/null || true)"
	autosave="${config_dir}/caddy/autosave.json"
	[[ -n "${config_dir}" ]] && podman_user_run grep -q '"admin":{"listen":"0.0.0.0:2019"' "${autosave}" 2>/dev/null || return 0
	podman_user_run cp -p "${autosave}" "${autosave}.pre-admin-socket"
	podman_user_run sed -i 's|"admin":{"listen":"0.0.0.0:2019"|"admin":{"listen":"unix//run/caddy-admin/admin.sock"|' "${autosave}"
}

configure_caddy_socket_activation() {
	local user_home quadlet_dir unit_dir config_dir autosave

	user_home="$(getent passwd "${podman_user}" | cut -d: -f6)"
	if [[ -z "${user_home}" ]]; then
		printf '%s\n' "Could not determine home directory for rootless Podman user ${podman_user}." >&2
		return 1
	fi
	quadlet_dir="${user_home}/.config/containers/systemd"
	unit_dir="${user_home}/.config/systemd/user"

	install_user_file "${quadlet_dir}/litepod-caddy.container" <<EOF
[Unit]
Description=litepod Caddy
Requires=litepod-caddy.socket
After=litepod-caddy.socket

[Container]
Image=docker.io/library/caddy:${caddy_image_tag}
ContainerName=litepod-caddy
Network=litepod-network
Exec=caddy run --resume --config /etc/caddy/${caddy_config_file}
Volume=${install_dir}/${caddy_config_file}:/etc/caddy/${caddy_config_file}:ro
Volume=litepod_caddy_data:/data
Volume=litepod_caddy_config:/config
Volume=litepod_caddy_admin:/run/caddy-admin

[Service]
Restart=always

[Install]
WantedBy=default.target
EOF
	# Listener order fixes the descriptors: fd/3 HTTP, fd/4 HTTPS, fdgram/5 HTTP/3 (UDP).
	install_user_file "${unit_dir}/litepod-caddy.socket" <<EOF
[Unit]
Description=litepod Caddy ports

[Socket]
ListenStream=80
ListenStream=443
ListenDatagram=443

[Install]
WantedBy=sockets.target
EOF
	podman_user_run systemctl --user daemon-reload

	# A Compose-managed Caddy holds 80/443 through rootlessport, and its saved config
	# listens on :80/:443 instead of the inherited sockets. Compose may already have
	# removed it as an orphan, so the config is rewritten whether or not it is found.
	podman_user_run podman stop litepod-caddy >/dev/null 2>&1 || true
	config_dir="$(podman_user_run podman volume inspect litepod_caddy_config --format '{{.Mountpoint}}' 2>/dev/null || true)"
	autosave="${config_dir}/caddy/autosave.json"
	if [[ -n "${config_dir}" ]] && podman_user_run grep -q -E '"listen":\[(":80"|"fd/3","fd/4"\])' "${autosave}" 2>/dev/null; then
		podman_user_run cp -p "${autosave}" "${autosave}.pre-fd"
		# Caddy refuses HTTP/3 on a TCP fd listener, so each listener names its protocols.
		# ":443" stays last: API releases that predate inherited sockets re-add it to
		# `listen`, and Caddy rejects the config when listen_protocols has fewer entries.
		podman_user_run sed -i 's/"listen":\[":80",":443"\]/"listen":["fd\/3","fd\/4","fdgram\/5",":443"],"listen_protocols":[["h1","h2"],["h1","h2"],["h3"],["h1","h2"]]/; s/"listen":\[":80"\]/"listen":["fd\/3"],"listen_protocols":[["h1","h2"]]/; s/"listen":\["fd\/3","fd\/4"\]/"listen":["fd\/3","fd\/4","fdgram\/5",":443"],"listen_protocols":[["h1","h2"],["h1","h2"],["h3"],["h1","h2"]]/' "${autosave}"
	fi
	# Drop the server-wide protocols override older revisions of this installer added.
	if [[ -n "${config_dir}" ]]; then
		podman_user_run sed -i 's/"srv0":{"protocols":\["h1","h2"\],/"srv0":{/' "${autosave}" 2>/dev/null || true
	fi
	podman_user_run podman rm litepod-caddy >/dev/null 2>&1 || true
	# A running socket keeps its old listeners; stop both so changed ones bind again.
	podman_user_run systemctl --user stop litepod-caddy.service litepod-caddy.socket
	podman_user_run systemctl --user enable --now litepod-caddy.socket
	podman_user_run systemctl --user start litepod-caddy.service
}

configure_rootless_stack_service() {
	local user_home podman_bin unit_dir unit_file unit_tmp start_list stop_list

	user_home="$(getent passwd "${podman_user}" | cut -d: -f6)"
	if [[ -z "${user_home}" ]]; then
		printf '%s\n' "Could not determine home directory for rootless Podman user ${podman_user}." >&2
		return 1
	fi
	podman_bin="$(command -v podman)"
	if [[ -z "${podman_bin}" ]]; then
		printf '%s\n' "podman is unavailable after installation." >&2
		return 1
	fi
	unit_dir="${user_home}/.config/systemd/user"
	unit_file="${unit_dir}/litepod-stack.service"
	if [[ "${use_caddy_sockets:-false}" == true ]]; then
		start_list="litepod-dragonfly litepod-api"
		stop_list="litepod-api litepod-dragonfly"
	else
		start_list="litepod-dragonfly litepod-caddy litepod-api"
		stop_list="litepod-api litepod-caddy litepod-dragonfly"
	fi
	unit_tmp="$(mktemp)"
	cat > "${unit_tmp}" <<EOF
[Unit]
Description=litepod containers
Wants=network-online.target podman.socket
After=network-online.target podman.socket

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${install_dir}
# Start the installed containers; Compose up can replace UI-updated images
# with older tags and configuration hashes from the installation files.
ExecStart=${podman_bin} start ${start_list}
ExecStop=${podman_bin} stop ${stop_list}
TimeoutStartSec=0
TimeoutStopSec=120

[Install]
WantedBy=default.target
EOF
	as_root_run chown "${podman_user}:${podman_user}" "${unit_tmp}"
	podman_user_run install -d -m 0755 "${unit_dir}"
	podman_user_run install -m 0644 "${unit_tmp}" "${unit_file}"
	rm -f "${unit_tmp}"
	podman_user_run systemctl --user daemon-reload
	podman_user_run systemctl --user enable --now litepod-stack.service
	podman_user_run systemctl --user is-enabled --quiet litepod-stack.service
}

# BEGIN distro.sh sync — keep byte-for-byte identical to scripts/lib/distro.sh.
# This script ships standalone via
# `curl | bash` and can't source a sibling file.
distro_family() {
	local os_release_file="${DISTRO_OS_RELEASE_FILE:-/etc/os-release}" id='' id_like='' token
	if [[ -r "${os_release_file}" ]]; then
		id="$(sed -n 's/^ID=//p' "${os_release_file}" | head -n1 | tr -d '"')"
		id_like="$(sed -n 's/^ID_LIKE=//p' "${os_release_file}" | head -n1 | tr -d '"')"
	fi
	case "${id}" in
	debian | ubuntu)
		printf '%s\n' debian
		return 0
		;;
	fedora)
		printf '%s\n' fedora
		return 0
		;;
	arch)
		printf '%s\n' arch
		return 0
		;;
	alpine)
		printf '%s\n' alpine
		return 0
		;;
	esac
	for token in ${id_like}; do
		case "${token}" in
		debian | ubuntu)
			printf '%s\n' debian
			return 0
			;;
		fedora | rhel)
			printf '%s\n' fedora
			return 0
			;;
		arch)
			printf '%s\n' arch
			return 0
			;;
		esac
	done
	return 1
}

pkg_name() {
	local family="$1" logical="$2"
	case "${family}:${logical}" in
	debian:curl) printf '%s\n' curl ;;
	debian:openssl) printf '%s\n' openssl ;;
	debian:git) printf '%s\n' git ;;
	debian:podman) printf '%s\n' podman ;;
	debian:podman_compose) printf '%s\n' podman-compose ;;
	debian:uidmap) printf '%s\n' uidmap ;;
	debian:openssh_server) printf '%s\n' openssh-server ;;
	debian:which) printf '%s\n' which ;;
	debian:fail2ban) printf '%s\n' fail2ban ;;
	fedora:curl) printf '%s\n' curl ;;
	fedora:openssl) printf '%s\n' openssl ;;
	fedora:git) printf '%s\n' git ;;
	fedora:podman) printf '%s\n' podman ;;
	fedora:podman_compose) printf '%s\n' podman-compose ;;
	fedora:uidmap) printf '%s\n' shadow-utils ;;
	fedora:openssh_server) printf '%s\n' openssh-server ;;
	fedora:which) printf '%s\n' which ;;
	fedora:fail2ban) printf '%s\n' fail2ban ;;
	arch:curl) printf '%s\n' curl ;;
	arch:openssl) printf '%s\n' openssl ;;
	arch:git) printf '%s\n' git ;;
	arch:podman) printf '%s\n' podman ;;
	arch:podman_compose) printf '%s\n' podman-compose ;;
	arch:uidmap) : ;; # newuidmap/newgidmap ship in Arch's base `shadow` package already
	arch:openssh_server) printf '%s\n' openssh ;;
	arch:which) printf '%s\n' which ;;
	arch:fail2ban) printf '%s\n' fail2ban ;;
	alpine:curl) printf '%s\n' curl ;;
	alpine:openssl) printf '%s\n' openssl ;;
	alpine:git) printf '%s\n' git ;;
	alpine:podman) printf '%s\n' podman ;;
	alpine:podman_openrc) printf '%s\n' podman-openrc ;;
	alpine:podman_compose) printf '%s\n' podman-compose ;;
	alpine:oci_runtime) printf '%s\n' crun ;;
	alpine:iptables) printf '%s\n' iptables ;;
	alpine:uidmap) : ;; # rootful only on Alpine, no newuidmap needed
	alpine:openssh_server) printf '%s\n' openssh ;;
	alpine:which) printf '%s\n' which ;;
	alpine:sudo) printf '%s\n' sudo ;;
	alpine:bash) printf '%s\n' bash ;;
	alpine:fail2ban) printf '%s\n' fail2ban ;;
	*)
		printf 'pkg_name: unknown package %s for %s\n' "${logical}" "${family}" >&2
		return 1
		;;
	esac
}

pkg_refresh() {
	local family="$1" run="$2"
	case "${family}" in
	debian) "${run}" apt-get update ;;
	fedora) "${run}" dnf makecache ;;
	arch) "${run}" pacman -Sy ;;
	alpine) "${run}" apk update ;;
	*)
		printf 'pkg_refresh: unsupported family %s\n' "${family}" >&2
		return 1
		;;
	esac
}

pkg_install() {
	local family="$1" run="$2"
	shift 2
	local -a resolved=()
	local logical name
	for logical in "$@"; do
		name="$(pkg_name "${family}" "${logical}")" || return 1
		[[ -n "${name}" ]] && resolved+=("${name}")
	done
	[[ "${#resolved[@]}" -eq 0 ]] && return 0
	case "${family}" in
	debian) "${run}" apt-get install -y "${resolved[@]}" ;;
	fedora) "${run}" dnf install -y "${resolved[@]}" ;;
	arch) "${run}" pacman -S --noconfirm --needed "${resolved[@]}" ;;
	alpine) "${run}" apk add "${resolved[@]}" ;;
	*)
		printf 'pkg_install: unsupported family %s\n' "${family}" >&2
		return 1
		;;
	esac
}
# END distro.sh sync

# Podman and podman-compose live in Alpine's community repo, which setup-alpine
# leaves commented out.
alpine_prepare_repos() {
	local repos=/etc/apk/repositories main_line
	grep -qE '^[^#].*/community$' "${repos}" && return 0
	if grep -qE '^#[[:space:]]*https?://.*/community$' "${repos}"; then
		as_root_run sed -i -E 's|^#[[:space:]]*(https?://.*/community)$|\1|' "${repos}"
	else
		main_line="$(grep -E '^https?://.*/main$' "${repos}" | head -n 1 || true)"
		[[ -n "${main_line}" ]] || { printf '%s\n' "Could not find an Alpine main repository in ${repos}." >&2; return 1; }
		printf '%s\n' "${main_line%/main}/community" | as_root_run tee -a "${repos}" >/dev/null
	fi
}

# OpenRC counterpart of `systemctl enable --now`.
openrc_enable_now() {
	local service="$1" runlevel="${2:-default}"
	as_root_run rc-update add "${service}" "${runlevel}" >/dev/null 2>&1 || true
	as_root_run rc-service "${service}" status >/dev/null 2>&1 || as_root_run rc-service "${service}" start
}

install_packages() {
	local family
	family="$(distro_family)" || {
		printf '%s\n' "Unsupported Linux distribution. Install curl, openssl, Podman and podman-compose, then run this script again." >&2
		exit 1
	}
	if [[ "${family}" == alpine ]]; then
		alpine_prepare_repos
		pkg_refresh "${family}" as_root_run
		pkg_install "${family}" as_root_run bash curl openssl which podman podman_openrc podman_compose oci_runtime iptables
		return 0
	fi
	pkg_refresh "${family}" as_root_run
	pkg_install "${family}" as_root_run curl openssl which podman podman_compose uidmap
}

configure_default_registry() {
	local registry_dir="/etc/containers/registries.conf.d"
	local registry_file="${registry_dir}/99-litepod-default-registry.conf"

	as_root_run install -d -m 0755 "${registry_dir}"
	printf 'unqualified-search-registries = ["docker.io"]\n' |
		as_root_run tee "${registry_file}" >/dev/null
	as_root_run chmod 0644 "${registry_file}"
}

configure_fail2ban() {
	local family jail_file=/etc/fail2ban/jail.d/litepod-sshd.local
	if is_alpine; then
		printf '%s\n' "Skipping fail2ban on Alpine Linux (its sshd jail needs systemd's journal)."
		return 0
	fi
	if ! command -v fail2ban-client >/dev/null 2>&1; then
		family="$(distro_family)" || return 1
		pkg_refresh "${family}" as_root_run
		pkg_install "${family}" as_root_run fail2ban
	fi
	as_root_run install -d -m 0755 /etc/fail2ban/jail.d
	printf '[sshd]\nenabled = true\nbackend = systemd\nport = 22\nmaxretry = 5\nfindtime = 10m\nbantime = 1h\n' |
		as_root_run tee "${jail_file}" >/dev/null
	as_root_run systemctl enable --now fail2ban
	as_root_run systemctl restart fail2ban
}

litepod_image_repo="${LITEPOD_IMAGE_REPO:-docker.io/litepod/litepod}"
litepod_update_interval="${LITEPOD_UPDATE_INTERVAL:-3600}"

if [[ -d "${install_dir}" ]]; then
	exec 9<"${install_dir}"
	python3 -c '
import fcntl, sys
try:
    fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit("Another Litepod installer is running.")
' || exit 1
fi
if [[ -L "${install_dir}/.channel-pending" ]]; then
	switch_channel
	return
fi
if [[ "${1:-}" == --stable && ! -f "${env_file}" ]]; then
	echo 'No existing Litepod installation found. Use the original installation directory and Podman account.' >&2
	exit 1
fi
if [[ -f "${env_file}" ]]; then
	if [[ -n "${install_domain_arg}" ]] && ! has_wipe_flag "$@"; then
		saved_https_domain="$(sed -n 's/^LITEPOD_INSTALL_HTTPS_DOMAIN=//p' "${env_file}" | head -n 1)"
		requested_https_domain="${install_domain_arg,,}"
		if [[ "${requested_https_domain%.}" != "${saved_https_domain}" ]]; then
			printf '%s\n' 'Use --domain on a new installation. Change an existing domain in System > Instance > General.' >&2
			exit 1
		fi
	fi
	current_channel="$(sed -n 's/^LITEPOD_UPDATE_CHANNEL=//p' "${env_file}" | head -n 1)"
	current_channel="${current_channel:-stable}"
	if ! can_change_channel "${current_channel}" "${requested_channel}" "${allow_wipe}"; then
		echo 'Returning from Next requires --stable and preserves application volumes.' >&2
		exit 1
	fi
	if [[ "${current_channel}" != "${requested_channel}" && "${allow_wipe}" == false ]]; then
		if [[ "${requested_channel}" == stable && "${1:-}" != --stable ]]; then
			echo 'Run the installer with --stable for a guided return.' >&2
			exit 1
		fi
		switch_channel
		return
	fi
	if [[ "${1:-}" == --stable ]]; then
		echo 'Already on Stable.'
		return
	fi
fi
detect_public_ip() {
	local ip
	ip="$(curl -fsS4 --max-time 5 https://api.ipify.org 2>/dev/null)" \
		|| ip="$(curl -fsS4 --max-time 5 https://ifconfig.me 2>/dev/null)" \
		|| ip="$(curl -fsS4 --max-time 5 https://icanhazip.com 2>/dev/null | tr -d '[:space:]')" \
		|| true
	printf '%s' "${ip}"
}

resolve_litepod_image_tag
if [[ ! -f "${env_file}" || "${allow_wipe}" == true ]]; then
	public_ip="${LITEPOD_PUBLIC_IP:-$(detect_public_ip)}"

	if [[ -z "${public_ip}" ]]; then
		printf '%s\n' "Could not auto-detect the host's public IP (no outbound internet?)." >&2
		printf '%s\n' "Set LITEPOD_PUBLIC_IP and rerun this script." >&2
		exit 1
	fi

	if [[ -n "${install_domain_arg}" ]]; then
		install_https_domain="$(LITEPOD_HTTPS_DOMAIN="${install_domain_arg}" read_install_https_domain "${public_ip}")" || exit 1
	else
		install_https_domain="$(read_install_https_domain "${public_ip}")" || exit 1
	fi
fi
if [[ -f "${env_file}" && "${allow_wipe}" == true ]]; then
	resolve_then_confirm_channel_wipe "${current_channel}" "${requested_channel}" true wipe_channel_installation
fi

mkdir -p "${install_dir}"
chmod 755 "${install_dir}"
# cd out of the invoking shell's cwd (e.g. /root, unreadable to podman_user) so
# every later `runuser -u podman_user` below doesn't warn "cannot chdir to /root".
cd "${install_dir}"

prepare_system_packages() {
	if ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1 || \
	   ! command -v podman >/dev/null 2>&1 || ! command -v podman-compose >/dev/null 2>&1 || \
	   { is_alpine && [[ ! -x /etc/init.d/podman ]]; }; then
		install_packages
	fi

	configure_default_registry
	configure_fail2ban
}

install_progress_start "$PWD"
install_step "Update system packages" prepare_system_packages

check_host_resources() {
	local cores mem_kb mem_gib recommended_concurrency
	cores="$(nproc --all 2>/dev/null || echo 1)"
	mem_kb="$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
	mem_gib=$(( mem_kb / 1024 / 1024 ))

	printf '%s\n' "Host resources: ${cores} CPU core(s), ${mem_gib} GiB RAM."

	if (( cores < 2 || mem_gib < 4 )); then
		recommended_concurrency=1
	elif (( cores < 4 || mem_gib < 8 )); then
		recommended_concurrency=2
	else
		recommended_concurrency=3
	fi

	if (( recommended_concurrency < 3 )); then
		printf '%s\n' "Railpack builds use an isolated rootless BuildKit worker; concurrent builds on" >&2
		printf '%s\n' "a host this size can stall or crash it. After install, set Build Configuration ->" >&2
		printf '%s\n' "Max concurrent builds to ${recommended_concurrency} in Settings (default is 3)." >&2
	fi
}

# Without swap, a memory spike (a large `next build`, say) makes the kernel thrash the
# page cache instead of OOM-killing anything, freezing the whole host for minutes.
warn_no_swap() {
	printf '\n%s\n' "IMPORTANT: this server has no swap and the installer could not add it (${1})." >&2
	printf '%s\n' "Without swap a memory spike, such as a large build, can freeze the whole server" >&2
	printf '%s\n' "instead of failing one process. Add it yourself (4G here; use what your disk allows):" >&2
	printf '  %s\n\n' "sudo dd if=/dev/zero of=/swapfile bs=1M count=4096 && sudo chmod 600 /swapfile && sudo mkswap /swapfile && sudo swapon /swapfile && echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab" >&2
}

ensure_swap() {
	local swapfile=/swapfile size_gib avail_gib created=''
	[[ "${LITEPOD_SKIP_SWAP:-}" == 1 ]] && return 0
	[[ -n "$(awk 'NR > 1' /proc/swaps 2>/dev/null)" ]] && return 0
	if [[ -e "${swapfile}" ]]; then
		as_root_run swapon "${swapfile}" 2>/dev/null || { warn_no_swap "${swapfile} exists but is not usable swap"; return 0; }
	else
		avail_gib=$(( $(df -Pk / | awk 'NR == 2 {print $4}') / 1024 / 1024 ))
		# Largest size that still leaves 10 GiB free for images and volumes.
		for size_gib in 8 4 2; do
			(( avail_gib - size_gib >= 10 )) || continue
			# dd rather than fallocate: some filesystems reject a preallocated swapfile at swapon.
			as_root_run dd if=/dev/zero of="${swapfile}" bs=1M count=$(( size_gib * 1024 )) status=none 2>/dev/null && created="${size_gib}" && break
			as_root_run rm -f "${swapfile}"
		done
		[[ -n "${created}" ]] || { warn_no_swap "not enough free disk"; return 0; }
		# btrfs, LXC and OpenVZ refuse swapfiles here.
		if ! { as_root_run chmod 600 "${swapfile}" && as_root_run mkswap "${swapfile}" >/dev/null && as_root_run swapon "${swapfile}"; } 2>/dev/null; then
			as_root_run rm -f "${swapfile}"
			warn_no_swap "the filesystem or virtualization does not allow a swapfile"
			return 0
		fi
		printf 'IMPORTANT: this server had no swap; added a %sG swapfile at %s so memory spikes do not freeze it.\n' "${created}" "${swapfile}"
	fi
	grep -qE "^[[:space:]]*${swapfile}[[:space:]]" /etc/fstab ||
		printf '%s none swap sw 0 0\n' "${swapfile}" | as_root_run tee -a /etc/fstab >/dev/null
	printf 'vm.swappiness=10\n' | as_root_run tee /etc/sysctl.d/90-litepod-swap.conf >/dev/null
	# OpenRC only mounts the fstab swap at boot when the swap service is enabled.
	if is_alpine; then as_root_run rc-update add swap boot >/dev/null 2>&1 || true; fi
	as_root_run sysctl -q -w vm.swappiness=10 || true
}

# The kernel OOM killer only acts once reclaim fails, which can take many minutes;
# earlyoom kills the biggest process as soon as RAM and swap both run low.
ensure_earlyoom() {
	local family installed_now=false defaults=/etc/default/earlyoom
	[[ "${LITEPOD_SKIP_EARLYOOM:-}" == 1 ]] && return 0
	if ! command -v earlyoom >/dev/null 2>&1; then
		family="$(distro_family)" || return 0
		case "${family}" in
		# Package lists are only refreshed above when something was missing.
		debian) as_root_run apt-get install -y earlyoom || { as_root_run apt-get update && as_root_run apt-get install -y earlyoom; } ;;
		fedora) as_root_run dnf install -y earlyoom ;;
		arch) as_root_run pacman -S --noconfirm --needed earlyoom ;;
		alpine) as_root_run apk add earlyoom earlyoom-openrc ;;
		esac >/dev/null 2>&1 || {
			printf '%s\n' "Warning: could not install earlyoom; a memory spike may freeze this server. Install it with your package manager and run: sudo systemctl enable --now earlyoom" >&2
			return 0
		}
		installed_now=true
	fi
	# Leave a config the admin wrote themselves alone. --avoid only lowers a match's kill
	# priority; no quotes or `$` in the value, since systemd passes it through EnvironmentFile.
	if is_alpine; then
		defaults=/etc/conf.d/earlyoom
		if [[ "${installed_now}" == true ]] || grep -q 'litepod' "${defaults}" 2>/dev/null; then
			printf '%s\n' '# managed by the litepod installer' \
				'avoid_cmds="^(sshd|openrc|caddy|conmon|podman|pasta|aardvark-dns|api|dragonfly|postgres|mysqld|mariadbd|mongod)"' \
				'supervisor="supervise-daemon"' |
				as_root_run tee "${defaults}" >/dev/null
		fi
		openrc_enable_now earlyoom && as_root_run rc-service earlyoom restart >/dev/null 2>&1 ||
			printf '%s\n' "Warning: could not start earlyoom (rc-service earlyoom start)." >&2
		return 0
	fi
	if [[ "${installed_now}" == true ]] || grep -q 'litepod' "${defaults}" 2>/dev/null; then
		printf '%s\n' '# managed by the litepod installer' \
			'EARLYOOM_ARGS="-r 3600 --avoid ^(sshd|systemd|caddy|conmon|podman|pasta|aardvark-dns|api|dragonfly|postgres|mysqld|mariadbd|mongod)"' |
			as_root_run tee "${defaults}" >/dev/null
	fi
	as_root_run systemctl enable earlyoom >/dev/null 2>&1 && as_root_run systemctl restart earlyoom ||
		printf '%s\n' "Warning: could not start earlyoom (sudo systemctl enable --now earlyoom)." >&2
}

check_host_resources
ensure_swap
ensure_earlyoom

# ── Podman setup ─────────────────────────────────────────────────────────────

prepare_podman() {
	if [[ "${podman_mode}" == rootful ]]; then
		if is_alpine; then
			# cgroups is a boot service the podman init script depends on. The podman
			# service answers on /run/podman/podman.sock and restarts always/unless-stopped
			# containers when it starts.
			openrc_enable_now cgroups boot
			openrc_enable_now podman
			for _ in 1 2 3 4 5 6 7 8 9 10; do
				[[ -S /run/podman/podman.sock ]] && break
				sleep 1
			done
		else
			as_root_run systemctl enable --now podman.socket podman-restart.service
		fi
		as_root_run podman network exists litepod-network || as_root_run podman network create litepod-network
		podman_socket_path=/run/podman/podman.sock
	else
		uid="$(id -u "${podman_user}")"
		if [[ "$(loginctl show-user "${podman_user}" -p Linger --value 2>/dev/null)" != yes ]]; then
			as_root_run loginctl enable-linger "${podman_user}"
		fi
		if ! systemctl is-active --quiet "user@${uid}.service" 2>/dev/null; then
			as_root_run systemctl start "user@${uid}.service" 2>/dev/null || true
		fi
		if [[ "${as_root}" == true ]]; then
			podman_user_run systemctl --user enable --now podman.socket
			podman_user_run systemctl --user enable --now podman-restart.service
		else
			export XDG_RUNTIME_DIR="/run/user/${uid}"
			export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus"
			systemctl --user enable --now podman.socket
			systemctl --user enable --now podman-restart.service
		fi
		configure_rootless_network
		podman_user_run bash -c 'podman network exists litepod-network || podman network create litepod-network'
		podman_socket_path="/run/user/${uid}/podman/podman.sock"

		# Rootless Podman can't bind ports <1024 (80/443 for Caddy) unless the
		# kernel allows it. Lower the floor to 80 and persist it across reboots.
		unpriv_port_start="$(sysctl -n net.ipv4.ip_unprivileged_port_start 2>/dev/null || echo 1024)"
		if (( unpriv_port_start > 80 )); then
			printf 'Rootless Podman needs net.ipv4.ip_unprivileged_port_start <= 80 to bind :80/:443 (Caddy).\n'
			printf 'Currently %s — lowering it to 80 via sudo sysctl, persisted in /etc/sysctl.d.\n' "${unpriv_port_start}"
			as_root_run sysctl -w net.ipv4.ip_unprivileged_port_start=80
			printf 'net.ipv4.ip_unprivileged_port_start=80\n' | as_root_run tee /etc/sysctl.d/90-litepod-rootless-ports.conf >/dev/null

			unpriv_port_start="$(sysctl -n net.ipv4.ip_unprivileged_port_start 2>/dev/null || echo 1024)"
			if (( unpriv_port_start <= 80 )); then
				printf 'Confirmed: net.ipv4.ip_unprivileged_port_start is now %s.\n' "${unpriv_port_start}"
			fi
		fi
	fi

	if [[ ! -S "${podman_socket_path}" ]]; then
		printf '%s\n' "Podman's ${podman_mode} socket was not created at ${podman_socket_path}." >&2
		exit 1
	fi

	podman_socket="unix://${podman_socket_path}"
}

install_step "Configure Podman" prepare_podman
if [[ "${podman_mode}" == rootless ]] && (( unpriv_port_start > 80 )); then
	printf '%s\n' "Warning: sysctl still reports ${unpriv_port_start} after the change — some hosts" >&2
	printf '%s\n' "(containers/restricted VMs) block this at the hypervisor level. Caddy will fail to" >&2
	printf '%s\n' "bind :80/:443 below. Ask your host provider to allow it, or run rootful Podman" >&2
	printf '%s\n' "instead (sudo bash install.sh -> choose rootful)." >&2
fi

if [[ "${podman_mode}" == rootful ]]; then
	boot_exec_start="$(systemctl show podman-restart.service --property=ExecStart --value 2>/dev/null || true)"
else
	boot_exec_start="$(podman_user_run systemctl --user show podman-restart.service --property=ExecStart --value 2>/dev/null || true)"
fi
is_alpine || warn_unless_stopped_boot_support "${boot_exec_start}"
if [[ "${podman_mode}" == rootless ]]; then
	warn_outdated_pasta "$(podman_user_run podman info --format '{{.Host.RootlessNetworkCmd}} {{.Host.Pasta.Version}}' 2>/dev/null || true)"
fi

if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-}" != dumb ]]; then
	# Explicit text and background colors, so they read the same on light and dark terminals.
	c_green=$'\e[30;42m'; c_red=$'\e[97;41m'; c_yellow=$'\e[30;43m'; c_bold=$'\e[1m'; c_reset=$'\e[0m'
else
	c_green=''; c_red=''; c_yellow=''; c_bold=''; c_reset=''
fi

if [[ "${podman_mode}" == rootless ]]; then
	printf 'Podman mode: %srootless%s (user: %s, socket: %s)\n' \
		"${c_green}" "${c_reset}" "${podman_user}" "${podman_socket}"
else
	printf 'Podman mode: %srootful%s (socket: %s)\n' \
		"${c_red}" "${c_reset}" "${podman_socket}"
fi

resend_api_key="${RESEND_API_KEY:-}"
turnstile_secret="${TURNSTILE_SECRET:-}"

if [[ ! -f "${env_file}" ]]; then
 hash_secret="$(openssl rand -hex 32)"
	encryption_key="$(openssl rand -hex 32)"
	metrics_username="admin"
	metrics_password="$(openssl rand -hex 16)"
	dfly_password="$(openssl rand -hex 32)"
	setup_token="$(openssl rand -hex 32)"
	public_url="${PUBLIC_URL:-$(install_ip_url "${public_ip}")}"
	if [[ -n "${install_https_domain}" ]]; then
		if ! podman_object_is_absent volume litepod_data ||
			! podman_object_is_absent volume litepod_caddy_config ||
			! podman_object_is_absent container litepod-caddy; then
			printf '%s\n' 'Existing Litepod resources found. Use the original installation directory before configuring HTTPS.' >&2
			exit 1
		fi
		public_url="https://${install_https_domain}"
	fi

	cat > "${env_file}" <<-EOF
 HASH_SECRET=${hash_secret}
	ENCRYPTION_KEY=${encryption_key}
	METRICS_USERNAME=${metrics_username}
	METRICS_PASSWORD=${metrics_password}
	DFLY_PASSWORD=${dfly_password}
	SETUP_TOKEN=${setup_token}
	RESEND_API_KEY=${resend_api_key}
	TURNSTILE_SECRET=${turnstile_secret}
	LITEPOD_PUBLIC_IP=${public_ip}
	PUBLIC_URL=${public_url}
	LITEPOD_INSTALL_HTTPS_DOMAIN=${install_https_domain}
	LITEPOD_IMAGE_REPO=${litepod_image_repo}
	LITEPOD_IMAGE_TAG=${litepod_image_tag}
	LITEPOD_UPDATE_CHANNEL=${requested_channel}
	LITEPOD_VERSION_MANIFEST_URL=${litepod_version_manifest_url}
	LITEPOD_UPDATE_INTERVAL=${litepod_update_interval}
 CADDY_IMAGE_TAG=${caddy_image_tag}
	DRAGONFLY_IMAGE_TAG=${dragonfly_image_tag}
	EOF
	chmod 600 "${env_file}"

 printf '%s\n' "Created ${env_file}. Auto-generated HASH_SECRET, ENCRYPTION_KEY," >&2
	printf '%s\n' "and detected public IP ${public_ip}. Continuing install..." >&2
fi

upsert_env_value() {
	local key="$1" value="$2"
	if grep -q "^${key}=" "${env_file}"; then
		sed -i "s|^${key}=.*|${key}=${value}|" "${env_file}"
	else
		printf '%s=%s\n' "${key}" "${value}" >> "${env_file}"
	fi
}

if [[ -n "${LITEPOD_REVERSE_SSH_HOST+x}" ]]; then
	if [[ -n "${LITEPOD_REVERSE_SSH_HOST}" && ! "${LITEPOD_REVERSE_SSH_HOST}" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]]; then
		echo 'LITEPOD_REVERSE_SSH_HOST must be a hostname or IPv4 address.' >&2
		exit 1
	fi
	upsert_env_value LITEPOD_REVERSE_SSH_HOST "${LITEPOD_REVERSE_SSH_HOST}"
fi
upsert_env_value LITEPOD_IMAGE_REPO "${litepod_image_repo}"
upsert_env_value LITEPOD_IMAGE_TAG "${litepod_image_tag}"
upsert_env_value LITEPOD_UPDATE_CHANNEL "${requested_channel}"
upsert_env_value LITEPOD_VERSION_MANIFEST_URL "${litepod_version_manifest_url}"
upsert_env_value CADDY_IMAGE_TAG "${caddy_image_tag}"
upsert_env_value DRAGONFLY_IMAGE_TAG "${dragonfly_image_tag}"
if [[ -n "${resend_api_key}" ]]; then
	upsert_env_value RESEND_API_KEY "${resend_api_key}"
fi
if [[ -n "${turnstile_secret}" ]]; then
	upsert_env_value TURNSTILE_SECRET "${turnstile_secret}"
fi
if ! grep -q '^DFLY_PASSWORD=.' "${env_file}"; then
	upsert_env_value DFLY_PASSWORD "$(openssl rand -hex 32)"
fi

sed -i '/^LITEPOD_PODMAN_SOCKET=/d; /^LITEPOD_PODMAN_SOCKET_PATH=/d' "${env_file}"
printf 'LITEPOD_PODMAN_SOCKET=%s\nLITEPOD_PODMAN_SOCKET_PATH=%s\n' \
	"${podman_socket}" "${podman_socket_path}" >> "${env_file}"

mkdir -p "${install_dir}/railpack-builder/scripts"

cat > "${install_dir}/railpack-builder/Dockerfile" <<-'EOF'
# syntax=docker/dockerfile:1
# Ephemeral build container used by Railpack deploys. The API spawns one of
# these per deploy over the Podman socket, so no build tooling is ever needed on
# the host or in the (distroless) API runtime image.

FROM docker.io/moby/buildkit:rootless AS buildkit

# Debian rather than Alpine: `railpack prepare` downloads a glibc-linked mise
# binary at runtime, which cannot execute on musl.
FROM docker.io/library/debian:bookworm-slim
ARG RAILPACK_VERSION=v0.31.1

COPY --from=buildkit /usr/bin/buildctl /usr/local/bin/buildctl
COPY --from=buildkit /usr/bin/buildkitd /usr/local/bin/buildkitd
COPY --from=buildkit /usr/bin/buildkit-runc /usr/local/bin/buildkit-runc

RUN apt-get update \
 && apt-get install -y --no-install-recommends curl ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && install -d /workspace/source /workspace/inputs /output \
 && case "$(uname -m)" in \
      x86_64)  RAILPACK_ARCH=x86_64 ;; \
      aarch64|arm64) RAILPACK_ARCH=arm64 ;; \
      *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;; \
    esac \
 && curl -fsSL "https://github.com/railwayapp/railpack/releases/download/${RAILPACK_VERSION}/railpack-${RAILPACK_VERSION}-${RAILPACK_ARCH}-unknown-linux-musl.tar.gz" \
    | tar -xz -C /usr/local/bin railpack \
 && chmod +x /usr/local/bin/railpack \
 && railpack --version

COPY scripts/railpack-prepare.sh /usr/local/bin/railpack-prepare
COPY scripts/railpack-build.sh /usr/local/bin/railpack-build
RUN chmod +x /usr/local/bin/railpack-prepare /usr/local/bin/railpack-build

ENTRYPOINT ["/usr/local/bin/railpack-prepare"]
EOF

cat > "${install_dir}/railpack-builder/scripts/railpack-prepare.sh" <<-'EOF'
#!/bin/sh
# Generates a Railpack plan with access to application data. The actual build
# runs later in an unprivileged container with no /data mount.
set -eu

: "${CONTEXT_DIR:?CONTEXT_DIR is required}"
: "${OUT_DIR:?OUT_DIR is required}"

ENV_FILE="$OUT_DIR/build-env"
KEYS=""
if [ -f "$ENV_FILE" ]; then
    KEYS=$(cut -d= -f1 < "$ENV_FILE" | grep -v '^$' || true)
fi

echo "==> Preparing build plan"
set --
if [ -n "$KEYS" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$line" ] && continue
        export "$line"
        set -- "$@" --env "$line"
    done < "$ENV_FILE"
fi
railpack prepare "$CONTEXT_DIR" --plan-out "$OUT_DIR/railpack-plan.json" "$@"
EOF

cat > "${install_dir}/railpack-builder/scripts/railpack-build.sh" <<-'EOF'
#!/bin/sh
# Runs in the isolated, non-root Railpack build container. The API transfers
# only the prepared build inputs into this container; it never mounts /data.
set -eu

: "${IMAGE_TAG:?IMAGE_TAG is required}"
: "${CONTEXT_DIR:?CONTEXT_DIR is required}"
: "${PLAN_DIR:?PLAN_DIR is required}"
: "${OUT_DIR:?OUT_DIR is required}"

RAILPACK_FRONTEND="${RAILPACK_FRONTEND:-ghcr.io/railwayapp/railpack-frontend}"
BUILDKIT_ADDR="unix:///tmp/buildkit-runtime/buildkitd.sock"
BUILDKIT_LOG="$OUT_DIR/buildkitd.log"

# A rootless daemon per build keeps BuildKit's workers in this temporary
# container's cgroup. Podman has already placed this container in a rootless
# user namespace, so BuildKit runs as that mapped root rather than host root.
# The API applies the application's CPU/RAM limits to that cgroup. The native
# snapshotter avoids granting /dev/fuse to the build.
export XDG_RUNTIME_DIR=/tmp/buildkit-runtime
mkdir -p "$XDG_RUNTIME_DIR"
buildkitd --rootless --addr "$BUILDKIT_ADDR" \
    --root /tmp/buildkit \
    --oci-worker-snapshotter=native >"$BUILDKIT_LOG" 2>&1 &
BUILDKIT_PID=$!
cleanup_buildkit() {
    kill "$BUILDKIT_PID" 2>/dev/null || true
    wait "$BUILDKIT_PID" 2>/dev/null || true
}
trap cleanup_buildkit EXIT INT TERM

while [ ! -S /tmp/buildkit-runtime/buildkitd.sock ]; do
    if ! kill -0 "$BUILDKIT_PID" 2>/dev/null; then
        cat "$BUILDKIT_LOG" >&2 || true
        exit 1
    fi
    sleep 0.1
done

# Build-time environment. The API writes one KEY=VALUE per line so values never
# appear in argv (visible to anything that can read the process table).
ENV_FILE="$PLAN_DIR/build-env"
KEYS=""
if [ -f "$ENV_FILE" ]; then
    KEYS=$(cut -d= -f1 < "$ENV_FILE" | grep -v '^$' || true)
fi

if [ -n "$KEYS" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$line" ] && continue
        export "$line"
    done < "$ENV_FILE"
fi

# Railpack compiles those variables into BuildKit secret references, so every
# one of them has to be handed to buildctl as a secret or the build aborts with
# "secret NAME: not found". Only the names go through argv; buildctl reads the
# values from the environment exported above.
set --
for key in $KEYS; do
    set -- "$@" --secret "id=$key,env=$key"
done

echo "==> Building image $IMAGE_TAG"
buildctl --addr "$BUILDKIT_ADDR" build \
    --progress plain \
    --no-cache \
    --local "context=$CONTEXT_DIR" \
    --local "dockerfile=$PLAN_DIR" \
    --frontend=gateway.v0 \
    --opt "source=$RAILPACK_FRONTEND" \
    --opt filename=railpack-plan.json \
    "$@" \
    --output "type=docker,name=$IMAGE_TAG,dest=$OUT_DIR/image.tar"

echo "==> Build finished"
EOF
chmod +x "${install_dir}/railpack-builder/scripts/railpack-build.sh"
chmod +x "${install_dir}/railpack-builder/scripts/railpack-prepare.sh"

prepare_railpack() {
	if ! podman_user_run podman image exists localhost/litepod-railpack-builder:rootless-v2; then
		printf '%s\n' "Building Railpack builder image..."
		podman_user_run podman build -f "${install_dir}/railpack-builder/Dockerfile" -t localhost/litepod-railpack-builder:rootless-v2 "${install_dir}/railpack-builder"
	fi
}

# Alpine ships no unprivileged sudo user, and the API reaches this host over SSH
# as one. Creates it, unlocks it for key login (sshd refuses locked accounts) and
# grants the passwordless sudo that rootful Podman needs.
ensure_alpine_console_user() {
	local user="$1" rule
	command -v sudo >/dev/null 2>&1 || pkg_install alpine as_root_run sudo
	if ! id "${user}" >/dev/null 2>&1; then
		as_root_run adduser -D -s /bin/bash "${user}"
		printf '%s:%s\n' "${user}" "$(openssl rand -hex 24)" | as_root_run chpasswd
	fi
	rule="$(mktemp)"
	printf '%s ALL=(ALL) NOPASSWD:ALL\n' "${user}" > "${rule}"
	if as_root_run visudo -cf "${rule}" >/dev/null 2>&1; then
		as_root_run install -d -m 0750 /etc/sudoers.d
		as_root_run install -m 0440 -o root -g root "${rule}" /etc/sudoers.d/litepod-console
	fi
	rm -f -- "${rule}"
}

configure_local_console_ssh() {
	local family console_user console_home ssh_dir authorized_file key_dir public_key host_key fingerprint
	console_user="${podman_user:-${LITEPOD_HOST_USER:-${SUDO_USER:-}}}"
	if is_alpine; then
		[[ -z "${console_user}" || "${console_user}" == root ]] && console_user=litepod
		ensure_alpine_console_user "${console_user}"
	fi
	if [[ -z "${console_user}" || "${console_user}" == root ]] || ! id "${console_user}" >/dev/null 2>&1; then
		printf '%s\n' 'Local console setup requires an existing unprivileged installer user. Set LITEPOD_HOST_USER and rerun the installer.' >&2
		return 1
	fi
	if ! command -v sshd >/dev/null 2>&1 || ! command -v ssh-keygen >/dev/null 2>&1; then
		family="$(distro_family)" || return 1
		pkg_refresh "${family}" as_root_run
		pkg_install "${family}" as_root_run openssh_server
	fi
	as_root_run ssh-keygen -A
	if is_alpine; then
		openrc_enable_now sshd
	elif command -v systemctl >/dev/null 2>&1; then
		as_root_run systemctl enable --now sshd 2>/dev/null || as_root_run systemctl enable --now ssh
	fi
	key_dir="${install_dir}/host-console"
	mkdir -p "${key_dir}"
	chmod 700 "${key_dir}"
	if [[ ! -s "${key_dir}/id_ed25519" ]]; then
		ssh-keygen -q -t ed25519 -N '' -C litepod-local-console -f "${key_dir}/id_ed25519"
	fi
	chmod 600 "${key_dir}/id_ed25519"
	chmod 644 "${key_dir}/id_ed25519.pub"
	public_key="$(cat "${key_dir}/id_ed25519.pub")"
	console_home="$(getent passwd "${console_user}" | cut -d: -f6)"
	ssh_dir="${console_home}/.ssh"
	authorized_file="${ssh_dir}/authorized_keys"
	as_root_run install -d -m 0700 -o "${console_user}" -g "$(id -gn "${console_user}")" "${ssh_dir}"
	as_root_run touch "${authorized_file}"
	as_root_run sed -i '/ litepod-local-console$/d' "${authorized_file}"
	printf 'no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-user-rc %s\n' "${public_key}" | as_root_run tee -a "${authorized_file}" >/dev/null
	as_root_run chown "${console_user}:$(id -gn "${console_user}")" "${authorized_file}"
	as_root_run chmod 0600 "${authorized_file}"
	host_key=/etc/ssh/ssh_host_ed25519_key.pub
	[[ -s "${host_key}" ]] || { printf '%s\n' 'The SSH server has no ED25519 host key.' >&2; return 1; }
	printf 'host.containers.internal %s\n' "$(cat "${host_key}")" > "${key_dir}/known_hosts"
	chmod 644 "${key_dir}/known_hosts"
	fingerprint="$(ssh-keygen -lf "${host_key}" -E sha256 | awk '{print $2}')"
	sed -i '/^LITEPOD_LOCAL_SSH_USER=/d; /^LITEPOD_LOCAL_SSH_FINGERPRINT=/d' "${env_file}"
	printf 'LITEPOD_LOCAL_SSH_USER=%s\nLITEPOD_LOCAL_SSH_FINGERPRINT=%s\n' "${console_user}" "${fingerprint}" >> "${env_file}"
	allow_local_journal_cleanup "${console_user}"
}

# The maintenance action reaches this host over SSH as an unprivileged user. Best
# effort: without this rule the action still runs and reports the journal as skipped.
allow_local_journal_cleanup() {
	local console_user="$1" journalctl_path rule
	journalctl_path="$(command -v journalctl || true)"
	[[ -n "${journalctl_path}" ]] || return 0
	as_root_run sh -c 'PATH="${PATH}:/usr/sbin:/sbin"; command -v visudo' >/dev/null 2>&1 || return 0
	rule="$(mktemp)"
	# sudoers requires `=` to be escaped inside command arguments.
	printf '%s ALL=(root) NOPASSWD: %s --vacuum-size\\=200M\n' "${console_user}" "${journalctl_path}" > "${rule}"
	if as_root_run sh -c 'PATH="${PATH}:/usr/sbin:/sbin" visudo -cf "$1"' sh "${rule}" >/dev/null 2>&1; then
		as_root_run install -m 0440 -o root -g root "${rule}" /etc/sudoers.d/litepod-journal
	fi
	rm -f -- "${rule}"
}

install_step "Prepare the build environment" prepare_railpack
install_step "Set up the local console" configure_local_console_ssh

use_caddy_sockets=false
caddy_socket_activation_supported && use_caddy_sockets=true
install_https_domain="$(sed -n 's/^LITEPOD_INSTALL_HTTPS_DOMAIN=//p' "${env_file}" | head -n 1)"
caddy_config_file=Caddyfile
if [[ -n "${install_https_domain}" ]]; then
	caddy_config_file=caddy.json
	write_install_https_config "${install_https_domain}" "${use_caddy_sockets}" > "${install_dir}/${caddy_config_file}"
else
	caddy_bind=''
	if [[ "${use_caddy_sockets}" == true ]]; then
		caddy_bind=$'\tbind fd/3\n'
	fi

	cat > "${install_dir}/Caddyfile" <<-EOF
{
	# Unix socket on a volume only caddy and app mount: apps on litepod-network cannot reach it.
	admin unix//run/caddy-admin/admin.sock
}

:80 {
${caddy_bind}	# Container name, not the \`app\` service name - a deployed app's Compose file on
	# this network could claim \`app\` as a DNS alias and hijack the dashboard.
	reverse_proxy litepod-api:6001
}
EOF
fi

# Dragonfly starts one thread per CPU and needs 256MiB each out of 80% of RAM, and exits
# otherwise; cap threads at ~512MiB of RAM each so small hosts boot.
dragonfly_threads="$(nproc 2>/dev/null || echo 1)"
mem_mib="$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo 2>/dev/null || echo 0)"
(( mem_mib / 512 >= 1 && mem_mib / 512 < dragonfly_threads )) && dragonfly_threads=$(( mem_mib / 512 ))
(( mem_mib / 512 < 1 )) && dragonfly_threads=1

cat > "${compose_file}" <<-EOF
services:
  caddy:
    image: docker.io/library/caddy:\${CADDY_IMAGE_TAG:-${caddy_image_tag}}
    container_name: litepod-caddy
    command: ["caddy", "run", "--resume", "--config", "/etc/caddy/${caddy_config_file}"]
    ports:
      - "80:80"
      - "443:443"
      # HTTP/3 (QUIC); Caddy already advertises h3 on its :443 listener.
      - "443:443/udp"
    volumes:
      - ./${caddy_config_file}:/etc/caddy/${caddy_config_file}:ro
      - caddy_data:/data
      - caddy_config:/config
      - caddy_admin:/run/caddy-admin
    restart: unless-stopped

  dragonfly:
    image: docker.dragonflydb.io/dragonflydb/dragonfly:\${DRAGONFLY_IMAGE_TAG:-${dragonfly_image_tag}}
    container_name: litepod-dragonfly
    command: ["dragonfly", "--proactor_threads=${dragonfly_threads}"]
    restart: unless-stopped
    environment:
      DFLY_requirepass: \${DFLY_PASSWORD:?Set DFLY_PASSWORD in .env}
    # Only on the internal network: applications on litepod-network cannot reach it.
    networks: [control]

  app:
    image: \${LITEPOD_IMAGE_REPO:-docker.io/litepod/litepod}:\${LITEPOD_IMAGE_TAG:-${litepod_image_tag}}
    container_name: litepod-api
    environment:
      LITEPOD_REVERSE_SSH_HOST: \${LITEPOD_REVERSE_SSH_HOST:-}
      APP_ENV: production
      PORT: "6001"
      UI_DIST_PATH: /app/ui
      DATABASE_PATH: /var/lib/litepod/litepod.db
      HASH_SECRET: \${HASH_SECRET:?Set HASH_SECRET in .env}
      ENCRYPTION_KEY: \${ENCRYPTION_KEY:?Set ENCRYPTION_KEY in .env}
      SETUP_TOKEN: \${SETUP_TOKEN:-}
      METRICS_USERNAME: \${METRICS_USERNAME:?Set METRICS_USERNAME in .env}
      METRICS_PASSWORD: \${METRICS_PASSWORD:?Set METRICS_PASSWORD in .env}
      # Only its host is used, to trust the address of Caddy for forwarded headers.
      CADDY_URL: http://litepod-caddy:80
      CADDY_ADMIN_URL: unix:///run/caddy-admin/admin.sock
      DRAGONFLY_URL: redis://:\${DFLY_PASSWORD:?Set DFLY_PASSWORD in .env}@litepod-dragonfly:6379
      PODMAN_SOCKET: \${LITEPOD_PODMAN_SOCKET:?Set by scripts/install.sh}
      LITEPOD_DATA_DIR: /var/lib/litepod
      LITEPOD_DATA_VOLUME: litepod_data
      LITEPOD_PODMAN_NETWORK: litepod-network
      # The self-updater recreates this container under this name. Without it the
      # name is probed at boot, and a wrong answer costs Caddy's \`litepod-api:6001\`
      # catch-all.
      LITEPOD_CONTAINER_NAME: litepod-api
      LITEPOD_PUBLIC_IP: \${LITEPOD_PUBLIC_IP:?Set LITEPOD_PUBLIC_IP in .env}
      PUBLIC_URL: \${PUBLIC_URL:?Set PUBLIC_URL in .env}
      LITEPOD_INSTALL_HTTPS_DOMAIN: \${LITEPOD_INSTALL_HTTPS_DOMAIN:-}
      CORS_ORIGINS: \${PUBLIC_URL:?Set PUBLIC_URL in .env}
      RESEND_API_KEY: \${RESEND_API_KEY:-}
      TURNSTILE_SECRET: \${TURNSTILE_SECRET:-}
      LITEPOD_IMAGE_REPO: \${LITEPOD_IMAGE_REPO:-docker.io/litepod/litepod}
      LITEPOD_IMAGE_TAG: \${LITEPOD_IMAGE_TAG:-${litepod_image_tag}}
      LITEPOD_UPDATE_CHANNEL: \${LITEPOD_UPDATE_CHANNEL:-stable}
      LITEPOD_VERSION_MANIFEST_URL: \${LITEPOD_VERSION_MANIFEST_URL:-https://litepod.sh/version.json}
      LITEPOD_UPDATE_INTERVAL: \${LITEPOD_UPDATE_INTERVAL:-3600}
      LITEPOD_STACK_ENV_FILE: /etc/litepod-stack/.env
      LITEPOD_LOCAL_SSH_HOST: host.containers.internal
      LITEPOD_LOCAL_SSH_PORT: "22"
      LITEPOD_LOCAL_SSH_USER: \${LITEPOD_LOCAL_SSH_USER:?Repair with scripts/install.sh}
      LITEPOD_LOCAL_SSH_FINGERPRINT: \${LITEPOD_LOCAL_SSH_FINGERPRINT:?Repair with scripts/install.sh}
      LITEPOD_LOCAL_SSH_KEY_FILE: /run/litepod-host-ssh/id_ed25519
      LITEPOD_LOCAL_SSH_KNOWN_HOSTS_FILE: /run/litepod-host-ssh/known_hosts
    extra_hosts:
      - "host.containers.internal:host-gateway"
    volumes:
      - \${LITEPOD_PODMAN_SOCKET_PATH:?Set by scripts/install.sh}:\${LITEPOD_PODMAN_SOCKET_PATH:?Set by scripts/install.sh}
      - litepod_data:/var/lib/litepod
      - caddy_admin:/run/caddy-admin
      - ./:/etc/litepod-stack:rw
      - ./host-console/id_ed25519:/run/litepod-host-ssh/id_ed25519:ro
      - ./host-console/known_hosts:/run/litepod-host-ssh/known_hosts:ro
    networks: [default, control]
    depends_on:
      - caddy
      - dragonfly
    restart: unless-stopped

volumes:
  caddy_data:
  caddy_config:
  caddy_admin:
    name: litepod_caddy_admin
  litepod_data:
    name: litepod_data

networks:
  default:
    external: true
    name: litepod-network
  # API and Dragonfly only, no outbound access. Tenant Compose files may not join it.
  control:
    name: litepod-control
    internal: true
EOF

if [[ "${use_caddy_sockets}" == true ]]; then
	# Caddy is a Quadlet unit fed by litepod-caddy.socket, not a Compose service.
	sed -i '/^  caddy:$/,/^$/d; /^      - caddy$/d' "${compose_file}"
fi

start_litepod_services() {
	podman_user_run podman pull "${litepod_image_repo}:${litepod_image_tag}"
	podman_user_run podman-compose -f "${compose_file}" stop
	migrate_caddy_admin_socket
	podman_user_run podman-compose -f "${compose_file}" up -d --remove-orphans
	podman_user_run podman-compose -f "${compose_file}" ps
	if [[ "${use_caddy_sockets}" == true ]]; then
		configure_caddy_socket_activation
	fi
	if [[ "${podman_mode}" == rootless ]]; then
		configure_rootless_stack_service
	fi
}

install_step "Download and start Litepod" start_litepod_services

reported_ip="$(grep -m1 '^LITEPOD_PUBLIC_IP=' "${env_file}" | cut -d= -f2-)"
setup_token="$(grep -m1 '^SETUP_TOKEN=' "${env_file}" | cut -d= -f2- || true)"
ip_url="$(install_ip_url "${reported_ip}")/"
open_url="${ip_url}"
if [[ -n "${install_https_domain}" ]]; then
	open_url="https://${install_https_domain}/"
	if [[ ! -f "${install_dir}/.https-setup-ready" ]]; then
		printf '%s\n' "Waiting for a trusted HTTPS certificate for ${install_https_domain}..."
		install_step "Verify HTTPS" wait_for_install_https "${install_https_domain}"
		touch "${install_dir}/.https-setup-ready"
	else
		open_url='Use the domain configured in System > Instance > General.'
		setup_token=''
	fi
fi

printf '\n%s%s%s\n\n' "${c_green}" "Litepod is running." "${c_reset}"
printf '  %-10s%s%s%s\n' "Open:" "${c_bold}" "${open_url}" "${c_reset}"
printf '  %-10s%s\n' "Public IP:" "${reported_ip}"
if [[ -n "${install_https_domain}" ]]; then
	printf '  %-10s%s (use the HTTPS domain to open the dashboard)\n' "IP URL:" "${ip_url}"
fi
printf '  %-10s%s\n' "Version:" "${litepod_image_tag} (${requested_channel})"
printf '  %-10s%s\n' "Files:" "${install_dir}"
printf '  %-10s%s\n' "Docs:" "https://docs.litepod.sh"
printf '\n%s\n' "Firewall: open inbound TCP 80 and 443, and UDP 443 (HTTP/3), in this server and in your provider's cloud firewall."

printf '%s\n' "Optional Reverse SSH: System > Instance > General. Use a direct hostname or IPv4 address and allow inbound TCP on the port shown there (7022 by default) only when enabled."

# Not indented, so copying the whole line cannot add spaces to the token.
if [[ -n "${setup_token}" ]]; then
	printf '\n%s\n' "Setup token, needed once to create the first administrator (also in ${env_file}):"
	printf '%s%s%s\n' "${c_yellow}" "${setup_token}" "${c_reset}"
fi

if [[ -z "${install_https_domain}" ]]; then
	printf '\n%s\n' "To enable automatic HTTPS with Caddy, sign in and open System > Instance > General > Server domain."
fi
printf '\n%s\n' "Telemetry: one anonymous ping a day, only to know this install exists and is still alive."
printf '%s\n' "Turn it off after signing in, under System > Telemetry."
}

install_script_source="${BASH_SOURCE[0]-}"
if should_run_installer_main "${install_script_source}" "$0"; then
	main "$@"
fi
