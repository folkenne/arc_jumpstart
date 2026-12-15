#!/bin/sh
set -eu
stage=guest-start
installer_log=/var/log/arcbox-install-agent.log
record() (
    umask 077
    printf '%s %s\n' "${2:-$(date -u '+%Y-%m-%dT%H:%M:%SZ')}" "$1" >> "$installer_log"
)
finish() {
    code=$?
    trap - 0
    record "Stopped at $stage with exit $code." "${package_failed_at:-}" || :
    exit "$code"
}

snapshot() {
    if [ ! -e "$1" ]; then printf missing
    elif [ ! -f "$1" ]; then printf unavailable
    else stat -Lc '%d:%i:%s' -- "$1" 2>/dev/null || printf unavailable
    fi
}

capture_append() (
    umask 077
    after=$(snapshot "$1")
    case "$after" in missing|unavailable) printf '%s' "$after"; exit ;; esac
    case "$2" in missing|unavailable) printf unbound; exit ;; esac
    old_size=${2##*:}
    size=${after##*:}
    if [ "${2%:*}" != "${after%:*}" ] || [ "$size" -lt "$old_size" ]; then
        printf unstable
        exit
    fi
    bytes=$((size - old_size))
    state=captured
    if [ "$bytes" -eq 0 ]; then printf unchanged; exit; fi
    if [ "$bytes" -gt 32768 ]; then bytes=32768; state=truncated; fi
    if ! dd if="$1" of="$3" bs=4096 iflag=skip_bytes,count_bytes \
            skip="$((size - bytes))" count="$bytes" status=none 2>/dev/null; then
        printf unavailable
    elif ! copied=$(wc -c 2>/dev/null < "$3"); then
        printf unavailable
    elif [ "$(snapshot "$1")" != "$after" ] || [ "$copied" -ne "$bytes" ]; then
        printf unstable
    else
        printf '%s' "$state"
    fi
)

package_clue() {
    for source do
        [ -f "$source" ] || continue
        if LC_ALL=C grep -aiqE '^E: (Could not get lock|Unable to acquire the dpkg frontend lock)' "$source"; then printf apt-lock; return; fi
        if LC_ALL=C grep -aiqE '^E: (Unmet dependencies|Unable to correct problems)' "$source"; then printf apt-dependency; return; fi
        if LC_ALL=C grep -aiqE '^E: (Failed to fetch|Unable to fetch some archives)' "$source"; then printf apt-download; return; fi
        if LC_ALL=C grep -aiqE '^dpkg: error' "$source"; then printf dpkg-error; return; fi
    done
    printf unclassified
}

trap finish 0
record 'Linux Arc installer started.'

# Host-to-guest transport remains stdin; the agent retains its original authentication flag.
stage=input
IFS= read -r access_token
case "$access_token" in ''|*[!A-Za-z0-9._-]*) exit 1 ;; esac
test "$#" -eq 4

stage=firewall
record 'Applying the nested Azure IMDS firewall baseline.'
sudo ufw --force enable >/dev/null 2>&1
sudo ufw deny out from any to 169.254.169.254 >/dev/null 2>&1
sudo ufw default allow incoming >/dev/null 2>&1

stage=apt-controller
helper="$(dirname -- "$0")/arcbox_apt.py"
umask 077
if ! command -v python3 >/dev/null || ! command -v apt-get >/dev/null ||
   ! command -v dpkg >/dev/null || ! command -v dpkg-query >/dev/null ||
   ! capture=$(mktemp -d /var/lib/arcbox-provisioning/package.XXXXXXXXXX 2>/dev/null); then
    record 'APT controller prerequisites or private capture are unavailable.' || :
    printf 'ArcBoxAptControllerUnavailable\n'
    exit 125
fi

stage=package-install
record 'Downloading the official Microsoft installer via verified HTTPS, observing APT locks and running it unchanged.'
apt_log=/var/log/apt/term.log
dpkg_log=/var/log/dpkg.log
apt_before=$(snapshot "$apt_log")
dpkg_before=$(snapshot "$dpkg_log")
code=0
result=$(python3 -I -B "$helper" install-vendor "$capture" 2>/dev/null) || code=$?
python3 -I -B "$helper" emit "$capture" 2>/dev/null ||
    record 'Could not return the APT wait summary.' || :
source=${result##* }
result=${result% *}
if [ "$code" -eq 125 ] && [ "$source" = download ]; then
    stage=download
    record 'The Microsoft installer download or HTTPS endpoint could not be verified. No installer was launched.' || :
    printf 'ArcBoxVendorDownloadFailed\n'
    exit 125
fi
if [ "$code" -eq 125 ] && [ "$source" != native ]; then
    stage=apt-controller
    record 'The local vendor file, preconditions or completed installation could not be verified. See the private capture.' || :
    printf 'ArcBoxAptControllerUnavailable\n'
    exit 125
fi

if [ "$code" -ne 0 ]; then
    package_failed_at=${result%% *}
    installer_state=${result#* }
    if [ -z "$installer_state" ] || [ "$result" = "$installer_state" ]; then
        package_failed_at=unknown
        installer_state=unavailable
    fi
    apt_state=unavailable
    dpkg_state=unavailable
    clue=unclassified
    if [ -n "$capture" ]; then
        apt_state=$(capture_append "$apt_log" "${apt_before:-unavailable}" "$capture/apt.log") || apt_state=unavailable
        dpkg_state=$(capture_append "$dpkg_log" "${dpkg_before:-unavailable}" "$capture/dpkg.log") || dpkg_state=unavailable
        for source in installer apt dpkg; do
            case "$source" in installer) state=$installer_state ;; apt) state=$apt_state ;; dpkg) state=$dpkg_state ;; esac
            case "$state" in
                captured|truncated|truncated-or-limit)
                    clue=$(package_clue "$capture/$source.log") || clue=unclassified
                    [ "$clue" = unclassified ] || break
                    ;;
            esac
        done
        (umask 077; printf '%s\n' "$package_failed_at $code $installer_state $apt_state $dpkg_state" > "$capture/result") 2>/dev/null ||
            record 'Could not save package capture metadata.' || :
    fi
    capture_id=${capture##*/}
    printf 'ArcBoxPackageFailure:v1:%s:%s:%s:%s:%s:%s:%s\n' \
        "$code" "$package_failed_at" "${capture_id:-none}" "$installer_state" "$apt_state" "$dpkg_state" "$clue" || :
    exit "$code"
fi
rm -f -- "$capture/installer.log" "$capture/first-package-error.log" 2>/dev/null ||
    record 'Could not discard the private package buffer after success.' || :
resource_name=$(hostname | sed -e "s/\b\(.\)/\u\1/g")

stage=agent-connect
record 'Calling azcmagent connect; see /var/opt/azcmagent/log/azcmagent.log for agent diagnostics.'
command -v azcmagent >/dev/null || exit 127
code=0
output=$(azcmagent connect --access-token "$access_token" --resource-group "$1" --tenant-id "$2" --location "$3" \
    --subscription-id "$4" --resource-name "$resource_name" --cloud AzureCloud --tags 'Project=jumpstart_arcbox,createdBy=copilot' \
    --correlation-id 'd009f5dd-dba8-4ac7-bac9-b54ef3a6671a' 2>&1) || code=$?
unset access_token
printf 'ArcBoxConnectExit:%d\n' "$code"
# No free text or query strings leave this command. The client still verifies the resource and tenant.
printf '%s\n' "$output" | grep -Eio \
    '\bAZCM[0-9]{4}\b|(^|[[:space:]])https://portal\.azure\.com/#(@[a-f0-9-]{36})?/resource/subscriptions/[a-f0-9-]{36}/resourceGroups/[a-z0-9._()-]+/providers/Microsoft\.HybridCompute/machines/[a-z0-9._-]+(/overview)?([[:space:]]|$)' || :
unset output
if [ "$code" -eq 0 ]; then stage=completed; fi
exit "$code"
