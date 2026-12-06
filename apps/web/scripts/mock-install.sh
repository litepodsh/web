#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../public/install.sh"

mock_stage=0
failed_stage=0
case "${1:-}" in
	'') ;;
	--fail) failed_stage=5 ;;
	--random) failed_stage=$(( RANDOM % 6 + 1 )) ;;
	*)
		printf '%s\n' 'Usage: bash apps/web/scripts/mock-install.sh [--fail | --random]' >&2
		exit 2
		;;
esac

simulate() {
	local error="$1"
	shift
	while (( $# > 1 )); do
		printf '%s\n' "$1"
		sleep "${LITEPOD_MOCK_DELAY:-0.25}"
		shift
	done
	if (( mock_stage == failed_stage )); then
		printf 'Error: %s\n' "${error}" >&2
		return 1
	fi
	printf '%s\n' "$1"
}

mock_step() {
	local title="$1"
	shift
	(( ++mock_stage ))
	install_step "${title}" simulate "$@"
}

print_install_intro ' (preview)'
as_root=true
install_progress_start "${TMPDIR:-/tmp}"
mock_step 'Update system packages' 'The package repository timed out.' \
	'Reading package indexes' 'Downloading repository metadata' \
	'Resolving dependencies' 'Downloading Podman' 'Downloading podman-compose' \
	'Installing Podman' 'Installing podman-compose' 'Packages are up to date'
mock_step 'Configure Podman' 'The Podman socket could not be started.' \
	'Enabling the Podman socket' 'Creating litepod-network' 'Podman is ready'
mock_step 'Prepare the build environment' 'The BuildKit image download was interrupted.' \
	'Pulling the BuildKit base image' 'Installing Railpack' 'Build image is ready'
mock_step 'Set up the local console' 'The SSH server has no ED25519 host key.' \
	'Checking OpenSSH' 'Preparing console credentials' 'Console is ready'
mock_step 'Download and start Litepod' 'Could not bind TCP port 80. It is already in use.' \
	'Resolving Litepod image' 'Copying layer 1 of 3' 'Copying layer 2 of 3' 'Copying layer 3 of 3' \
	'Starting Dragonfly' 'Starting Litepod API' 'Starting Caddy' 'Containers are running'
mock_step 'Verify HTTPS' 'Caddy could not obtain a trusted certificate. Check DNS.' \
	'Waiting for Caddy' 'Checking the Litepod health endpoint' 'HTTPS is ready'

printf '\n%sLitepod is running.%s (Preview)\n\n' "${install_done_color:-}" "${install_color_reset:-}"
printf '  %-10s%s\n' 'Open:' 'https://litepod.example/' 'Public IP:' '203.0.113.10' 'IP URL:' 'http://203.0.113.10/' 'Version:' 'v0.3.44 (stable)' 'Files:' '/opt/litepod'
printf '\n%s\n%s\n' 'Setup token (example):' 'demo-setup-token'
printf '\n%s\n' 'Firewall: allow inbound TCP 80 and 443, and UDP 443.'
