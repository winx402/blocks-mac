#!/bin/sh
[ -z "$SSH_ASKPASS_PROMPT" ] || exit 1
case "$BLOCKS_SSH_ASKPASS_METHOD:$1" in
    password:*"'s password: "|privateKey:"Enter passphrase for key "*) ;;
    *) exit 1 ;;
esac
exec /usr/bin/nc -dU "$BLOCKS_SSH_REPLY"
