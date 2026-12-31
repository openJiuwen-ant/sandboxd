#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
make_command=${MAKE:-make}
probe='sh -c '\''printf "%s\n" "$$CGO_CFLAGS" "$$CGO_LDFLAGS"'\'''
linker_flags='-L/opt/lib -Wl,-rpath,$ORIGIN/../lib'

for target in release-binary release-cli; do
    actual=$(CGO_CFLAGS='-O2 -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3' \
        CGO_LDFLAGS="$linker_flags" \
        "$make_command" "$target" GO="$probe" RELEASE_CGO_CFLAGS=-fstack-protector-strong)
    expected=$(printf '%s\n' \
        '-O2 -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3 -fstack-protector-strong' \
        "$linker_flags -Wl,-z,relro,-z,now")
    if [ "$(printf '%s\n' "$actual" | tail -n 2)" != "$expected" ]; then
        printf '%s did not preserve caller flags:\n%s\n' "$target" "$actual" >&2
        exit 1
    fi

    actual=$(CGO_CFLAGS= CGO_LDFLAGS= "$make_command" "$target" GO="$probe" \
        RELEASE_CGO_CFLAGS=-fstack-protector-strong)
    expected=$(printf '%s\n' '-fstack-protector-strong -D_FORTIFY_SOURCE=2' '-Wl,-z,relro,-z,now')
    if [ "$(printf '%s\n' "$actual" | tail -n 2)" != "$expected" ]; then
        printf '%s did not apply the default flags:\n%s\n' "$target" "$actual" >&2
        exit 1
    fi
done
