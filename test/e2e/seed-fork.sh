#!/usr/bin/env bash
# Run on a seed-enabled sandboxd node with static BusyBox and mkfs.erofs.
set -euo pipefail
trap 'echo "FAIL line=$LINENO command=$BASH_COMMAND" >&2' ERR

: "${RUNSC_BINARY:?}" "${SEED_HELPER:?}" "${RUNSC_ROOT:?}" "${SOCKET:?}"
platform=${RUNSC_PLATFORM:-kvm}
sbox=${SBOX_BINARY:-sbox}
fixture=$(mktemp -d)
seed=seed-${fixture##*.}
a=sbox-${seed}-a
b=sbox-${seed}-b
ro=sbox-${seed}-ro
bad=sbox-${seed}-bad
client=("$sbox" --address "$SOCKET" --timeout 30s)
helper=("$SEED_HELPER" "--runsc=$RUNSC_BINARY" "--root=$RUNSC_ROOT" "--platform=$platform" --cpu-num=1 --network=none --directfs=false --ignore-cgroups)
runsc=("$RUNSC_BINARY" "--root=$RUNSC_ROOT")
cleanup() {
    for id in "$a" "$b" "$ro" "$bad-1" "$bad-2"; do
        "${client[@]}" delete "$id" >/dev/null 2>&1 || true
    done
    "${helper[@]}" delete "$seed" >/dev/null 2>&1 || true
    if [[ ${KEEP_SEED_FIXTURE:-0} = 1 ]]; then echo "fixture=$fixture"; else rm -rf "$fixture"; fi
}
trap cleanup EXIT
mkdir -p "$fixture/image"/{tmp,proc,dev,sys,workspace} "$fixture/rootfs" "$fixture/host-a" "$fixture/host-b"
printf a >"$fixture/host-a/owner"
printf b >"$fixture/host-b/owner"
cp "${BUSYBOX:-/bin/busybox}" "$fixture/image/busybox"
cat >"$fixture/image/warm.sh" <<'GUEST'
set -eu
read -r warm </proc/sys/kernel/random/uuid
exec 3<>/proc/gvisor/checkpoint
printf 1 >&3
read -r action <&3
test "$action" = restore
exec 3>&-
echo "$warm" >/tmp/inherited
/busybox cat /workspace/owner >/tmp/workspace-owner
exec /busybox sleep 3600
GUEST
mkfs.erofs -E noinline_data "$fixture/root.erofs" "$fixture/image" >/dev/null
jq -n --arg img "$fixture/root.erofs" '{
    ociVersion:"1.0.2",root:{path:"rootfs",readonly:true},
    process:{args:["/busybox","sh","/warm.sh"],env:["PATH=/"],cwd:"/",user:{uid:0,gid:0}},
    mounts:[{destination:"/tmp",type:"tmpfs",source:"tmpfs",options:["size=16m"]},
            {destination:"/workspace",type:"tmpfs",source:"tmpfs",options:["size=16m"]}],
    linux:{namespaces:[{type:"pid"},{type:"mount"},{type:"ipc"},{type:"uts"},{type:"network"}]},
    annotations:{"dev.gvisor.spec.rootfs.type":"erofs","dev.gvisor.spec.rootfs.source":$img,"dev.gvisor.spec.rootfs.overlay":""}
}' >"$fixture/config.json"
"${helper[@]}" "--bundle=$fixture" "--stdout=$fixture/seed.out" "--stderr=$fixture/seed.err" create "$seed"
"${client[@]}" start --template-id "$seed" --sandbox-id "$a" --env "CHILD=$a" --memory-mb 512 --mount "$fixture/host-a:/workspace" --quiet
"${client[@]}" start --template-id "$seed" --sandbox-id "$b" --env "CHILD=$b" --memory-mb 512 --mount "$fixture/host-b:/workspace" --quiet
attempt=0
for mount in "$fixture/host-a:/undeclared" "$fixture/absent:/workspace"; do
    attempt=$((attempt + 1))
    if "${client[@]}" start --quiet --sandbox-id "$bad-$attempt" --template-id "$seed" --mount "$mount" >"$fixture/rejected" 2>&1; then
        echo "start accepted an invalid workspace: $mount" >&2
        exit 1
    fi
    grep -Eq 'not a seed tmpfs slot|must be an existing directory' "$fixture/rejected"
done
guest() { "${runsc[@]}" exec "$1" /busybox "${@:2}"; }
resumed_owner() {
    guest "$1" sh -c '
        for attempt in $(/busybox seq 1 100); do
            if test -s /tmp/workspace-owner; then
                exec /busybox cat /tmp/workspace-owner
            fi
            /busybox sleep 0.05
        done
        echo "workload did not publish its workspace marker" >&2
        exit 1
    '
}
# The workload reads the host marker immediately after its checkpoint barrier.
[[ $(resumed_owner "$a") = a ]]
[[ $(resumed_owner "$b") = b ]]
for pair in "$a:a" "$b:b"; do
    id=${pair%:*}
    owner=${pair##*:}
    guest "$id" sh -c "echo $owner >/workspace/guest"
    [[ $(cat "$fixture/host-$owner/guest") = "$owner" ]]
    printf 'host-%s' "$owner" >"$fixture/host-$owner/update"
    [[ $(guest "$id" cat /workspace/update) = "host-$owner" ]]
done
guest "$a" touch /workspace/only-a
guest "$b" test ! -e /workspace/only-a
ln -s "$fixture/host-b" "$fixture/host-a/peer"
guest "$a" test ! -e /workspace/peer/owner
"${client[@]}" start --template-id "$seed" --sandbox-id "$ro" --mount "$fixture/host-a:/workspace:bind:ro" --quiet
[[ $(resumed_owner "$ro") = a ]]
if guest "$ro" touch /workspace/forbidden >"$fixture/readonly" 2>&1; then
    echo "read-only workspace accepted a write" >&2
    exit 1
fi
grep -qi 'read-only file system' "$fixture/readonly"
[[ ! -e "$fixture/host-a/forbidden" ]]
"${client[@]}" delete "$ro"
first=$(guest "$a" cat /tmp/inherited)
second=$(guest "$b" cat /tmp/inherited)
[[ -n $first && $first = "$second" ]]
guest "$a" touch /tmp/only-a
guest "$b" test ! -e /tmp/only-a
for id in "$a" "$b"; do
    state=$("${runsc[@]}" state "$id")
    config=$(jq -r .bundle <<<"$state")/config.json
    cg=$(jq -r '.linux.cgroupsPath // ""' "$config")
    if [[ -n $cg ]]; then
        [[ $(jq -r .linux.resources.memory.limit "$config") = 536870912 ]]
        grep -F -- "$cg" "/proc/$(jq -r .pid <<<"$state")/cgroup"
    fi
    guest "$id" cat /proc/gvisor/spec_environ | tr '\0' '\n' | grep -Fx "CHILD=$id"
done
guest_ip() { guest "$1" ip -o -4 addr | awk '!/ lo / {print $4}'; }
ip_a=$(guest_ip "$a")
ip_b=$(guest_ip "$b")
[[ -n $ip_a && -n $ip_b && $ip_a != "$ip_b" ]]
guest "$a" httpd -p 8099 -h /tmp
[[ $(guest "$b" wget -q -T 5 -O - "http://${ip_a%/*}:8099/inherited") = "$first" ]]
"${client[@]}" delete "$a"
if "${runsc[@]}" state "$a" >/dev/null 2>&1; then exit 1; fi
[[ $(guest "$b" cat /tmp/inherited) = "$first" ]]
[[ $(cat "$fixture/host-a/guest") = a ]]
guest "$b" sh -c 'echo alive >/workspace/after-delete'
[[ $(cat "$fixture/host-b/after-delete") = alive ]]
"${client[@]}" delete "$b"
if "${runsc[@]}" state "$b" >/dev/null 2>&1; then exit 1; fi
echo "PASS platform=$platform inherited=$first child_a=$ip_a child_b=$ip_b tcp=ok workspace_rw=ok workspace_isolation=ok readonly=ok child_delete=ok"
