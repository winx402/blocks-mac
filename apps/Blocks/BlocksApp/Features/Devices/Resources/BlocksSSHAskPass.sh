#!/bin/bash
[ -z "$SSH_ASKPASS_PROMPT" ] || exit 1
case "$1" in
    *"@blocks-device's password: ")
        request=password
        ;;
    *"@"*"'s password: ")
        # The configured route preserves OpenSSH's host label. The reply socket accepts
        # only helpers launched by the target SSH process, never by the jump client.
        [ "$BLOCKS_SSH_CONFIGURED_ROUTE" = 1 ] || exit 1
        request=password
        ;;
    "Enter passphrase for key "*)
        prefix="Enter passphrase for key '"
        suffix="': "
        request=key:
        if [[ $1 == "$prefix"*"$suffix" ]]; then
            path=${1#"$prefix"}
            path=${path%"$suffix"}
            # OpenSSH limits the displayed path to the first 100 bytes.
            if [[ ${#path} -lt 100 ]]; then
                request="key:${path##*/}"
            fi
        fi
        ;;
    *) exit 1 ;;
esac
# The helper stays a direct child of SSH. Only the challenge travels to nc's stdin.
exec /usr/bin/nc -U "$BLOCKS_SSH_REPLY" < <(printf '%s\0' "$request")
