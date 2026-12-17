#!/bin/bash
# Запуск через MDM от root.
# $1-$3 зарезервированы MDM, $4 — срок выдачи прав администратора в секундах (по умолчанию 900).

export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077

fail() {
    printf 'temp_admin: %s\n' "$*" >&2
    exit 1
}

lock_job() {
    if [[ -x /usr/bin/lockf ]]; then
        exec 9>>"$work/lock" || return 1
        /usr/bin/lockf -t 20 9
    else
        local i
        for ((i=0; i<20; i++)); do
            /usr/bin/shlock -p "$$" -f "$work/lock" && return 0
            sleep 1
        done
        return 1
    fi
}

account_name() {
    local name
    name=$(id -nu "$uid") || return 1
    case "$name" in
        ''|root|loginwindow|Guest|guest|_*|-*) return 1 ;;
    esac
    [[ $(id -u "$name") == "$uid" ]] || return 1
    [[ $(dsmemberutil getuuid -U "$name") == "$guid" ]] || return 1
    printf '%s\n' "$name"
}

account_absent() {
    local users members
    users=$(dscl . -list /Users GeneratedUID) || return 1
    [[ $users == *FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000* ]] || return 1
    [[ $users != *"$guid"* ]] || return 1
    members=$(dscl . -read /Groups/admin) || return 1
    [[ $members == *GroupMembership:* ]] || return 1
    if [[ $members == *"$guid"* ]]; then
        dscl . -delete /Groups/admin GroupMembers "$guid" || return 1
        members=$(dscl . -read /Groups/admin) || return 1
        [[ $members != *"$guid"* ]] || return 1
    fi
}

membership() {
    local result members
    result=$(dsmemberutil checkmembership -u "$uid" -G admin) || return 1
    case "$result" in
        'user is a member of the group') echo admin ;;
        'user is not a member of the group')
            members=$(dscl . -read /Groups/admin) || return 1
            [[ $members == *GroupMembership:* ]] || return 1
            if [[ $members == *"$guid"* ]]; then
                echo direct
            else
                echo standard
            fi
            ;;
        *) return 1 ;;
    esac
}

confirm_standard() {
    local i
    for ((i=0; i<5; i++)); do
        [[ $(membership) == standard ]] && return 0
        sleep 0.2
    done
    return 1
}

revoke() {
    local name status
    if ! name=$(account_name); then
        account_absent
        return $?
    fi
    status=$(membership) || return 1
    if [[ $status != standard ]]; then
        dseditgroup -o edit -n /Local/Default -d "$name" -t user admin || return 1
        confirm_standard || return 1
    fi
}

run_daemon() {
    export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
    umask 077
    work=${0%/*}
    uid=$1
    guid=$2
    label="com.ringo.admincheck.$guid"
    plist="/Library/LaunchDaemons/$label.plist"

    : > "$work/ready" || exit 1
    lock_job || exit 1
    [[ -f "$work/ready" ]] || exit 1
    exec 9>&-
    rm -f "$work/lock"

    if [[ -f "$work/pending" ]]; then
        deadline=0
        if [[ -f "$work/deadline" ]]; then
            IFS= read -r deadline < "$work/deadline" || deadline=0
            [[ $deadline =~ ^[1-9][0-9]{0,11}$ ]] || deadline=0
        fi
        while :; do
            now=$(date +%s) || exit 1
            remaining=$((deadline - now))
            (( remaining > 0 )) || break
            (( remaining <= 10 )) || remaining=10
            sleep "$remaining" || exit 1
        done

        if ! revoke; then
            logger -t "$label" "Cannot confirm admin removal for UID $uid. Will retry."
            exit 1
        fi
        rm -f "$work/pending" || exit 1
        logger -t "$label" "UID $uid is no longer an admin."
    fi

    rm -f "$plist" || exit 1
    rm -f "$work/ready" "$work/deadline" "$work/deadline.tmp" "$work/lock" "$work/revoke.sh"
    rmdir "$work"
    exec launchctl bootout "system/$label"
}

confirm_grant() {
    local i
    for ((i=0; i<5; i++)); do
        [[ $(membership) == admin ]] && return 0
        sleep 0.2
    done
    return 1
}

cleanup() {
    if [[ $handoff == yes ]]; then
        [[ -x /usr/bin/lockf ]] || rm -f "$work/lock"
        return
    fi
    if [[ $loaded == yes ]]; then
        launchctl bootout "system/$label" || printf 'Cannot unload %s\n' "$label" >&2
    fi
    [[ $published == yes ]] && rm -f "$plist"
    rm -f "$work/job.plist" "$work/revoke.sh" "$work/lock" "$work/ready"
    rmdir "$work"
}

(( EUID == 0 )) || fail "Run as root."
duration=${4:-900}
[[ $duration =~ ^[0-9]{1,10}$ ]] || fail "Invalid duration in seconds."
duration=$((10#$duration))
(( duration > 0 )) || fail "Duration must be positive."

uid=$(stat -f %u /dev/console) || fail "Cannot determine console UID."
[[ $uid =~ ^[0-9]+$ ]] && (( uid >= 501 )) || fail "No regular console user."
guid=$(dsmemberutil getuuid -u "$uid") || fail "Cannot resolve UID $uid."
[[ $guid =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]] || fail "Invalid account UUID."
user=$(account_name) || fail "Invalid console account."
status=$(membership) || fail "Cannot check membership for $user."
[[ $status == standard ]] || fail "$user is already an admin. No changes."

label="com.ringo.admincheck.$guid"
plist="/Library/LaunchDaemons/$label.plist"
[[ ! -e $plist && ! -L $plist ]] || fail "Existing job: $plist"
if launchctl print "system/$label" >/dev/null 2>&1; then
    fail "Job already loaded: $label"
fi

work=$(mktemp -d /private/var/db/com.ringo.admincheck.XXXXXXXX) || fail "Cannot create work directory."
published=no
loaded=no
handoff=no
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
lock_job || fail "Cannot lock job."

declare -f lock_job account_name account_absent membership confirm_standard revoke run_daemon > "$work/revoke.sh" &&
    printf '%s\n' 'run_daemon "$@"' >> "$work/revoke.sh" &&
    /bin/bash -n "$work/revoke.sh" || fail "Cannot prepare revocation script."

cat > "$work/job.plist" <<EOF || fail "Cannot write plist."
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$work/revoke.sh</string>
        <string>$uid</string>
        <string>$guid</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>StartInterval</key><integer>30</integer>
</dict>
</plist>
EOF

chown root:wheel "$work/job.plist" && chmod 644 "$work/job.plist" &&
    plutil -lint "$work/job.plist" >/dev/null || fail "Invalid plist or permissions."

ln "$work/job.plist" "$plist" || fail "Cannot publish $plist."
published=yes
rm "$work/job.plist" || fail "Cannot remove staging link."
launchctl enable "system/$label" >/dev/null 2>&1 || true
launchctl bootstrap system "$plist" || fail "Cannot bootstrap $label."
loaded=yes
for ((i=0; i<50; i++)); do
    [[ -f $work/ready ]] && break
    sleep 0.2
done
[[ -f $work/ready ]] && launchctl print "system/$label" >/dev/null ||
    fail "Revocation daemon did not start."

[[ $(membership) == standard ]] || fail "Cannot confirm standard account."
[[ $(account_name) == "$user" && $(stat -f %u /dev/console) == "$uid" ]] ||
    fail "Console user changed."

handoff=yes
now=$(date +%s) || fail "Cannot read clock."
deadline=$((now + duration))
: > "$work/pending" || fail "Cannot arm revocation."
if ! dseditgroup -o edit -n /Local/Default -a "$user" -t user admin ||
   ! confirm_grant ||
   ! printf '%s\n' "$deadline" > "$work/deadline.tmp" ||
   ! mv "$work/deadline.tmp" "$work/deadline"; then
    if revoke; then
        rm -f "$work/pending"
        fail "Grant failed. $user is not an admin."
    fi
    fail "Grant or verification failed. Rollback unconfirmed, $label will retry."
fi
printf 'Granted admin to %s for %s seconds. Deadline (Unix): %s. Job: %s\n' \
    "$user" "$duration" "$deadline" "$label"
