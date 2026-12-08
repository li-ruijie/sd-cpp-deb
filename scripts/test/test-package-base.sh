#!/usr/bin/env bash
# Cover package-base.sh against a synthetic archive shaped like upstream's, so
# the suite runs offline and in about a second rather than fetching 33 MB.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script="$here/../package-base.sh"
pass=0
fail=0

ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else
            bad "$1"; printf '       expected %s, got %s\n' "$3" "$2"; fi }

# Upstream's shape: two executables, versioned library triplets stored as three
# byte-identical copies, unversioned objects, and the four licence files. Stored
# with bare names rather than a ./ prefix, since upstream's archive is flat and
# the dedup glob in package-base.sh matches on that.
make_zip() {
    local dir out
    out=$1
    dir=$(mktemp -d)
    printf '#!/bin/true\n' > "$dir/sd-cli"
    printf '#!/bin/true\n' > "$dir/sd-server"
    printf 'real webp library\n' > "$dir/libwebp.so.7.2.0"
    cp "$dir/libwebp.so.7.2.0" "$dir/libwebp.so.7"
    cp "$dir/libwebp.so.7.2.0" "$dir/libwebp.so"
    printf 'ggml base\n' > "$dir/libggml-base.so.0.19.0"
    cp "$dir/libggml-base.so.0.19.0" "$dir/libggml-base.so.0"
    cp "$dir/libggml-base.so.0.19.0" "$dir/libggml-base.so"
    printf 'cpu variant\n'   > "$dir/libggml-cpu-haswell.so"
    printf 'the library\n'   > "$dir/libstable-diffusion.so"
    printf 'MIT for ggml\n'  > "$dir/ggml.txt"
    printf 'MIT for sd.cpp\n' > "$dir/stable-diffusion.cpp.txt"
    printf 'BSD for libwebp\n' > "$dir/libwebp.txt"
    printf 'BSD for libwebm\n' > "$dir/libwebm.txt"
    ( cd "$dir" && zip -q "$out" ./* )
    rm -rf "$dir"
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
zip_path="$work/archive.zip"
make_zip "$zip_path"

echo "== a well-formed archive produces a .deb =="
deb=$("$script" "$zip_path" 0.0.829 "$work/out" 2>"$work/err")
rc=$?
check "exit status" "$rc" "0"
[ "$rc" -eq 0 ] || sed 's/^/       /' "$work/err"
check "printed path" "$deb" "$work/out/sd-cpp_0.0.829_amd64.deb"
[ -f "$deb" ] && ok "the file exists" || bad "the file exists"

echo "== the control file is right =="
ctrl=$(dpkg-deb -f "$deb")
check "package"      "$(printf '%s' "$ctrl" | awk '/^Package:/{print $2}')" "sd-cpp"
check "version"      "$(printf '%s' "$ctrl" | awk '/^Version:/{print $2}')" "0.0.829"
check "architecture" "$(printf '%s' "$ctrl" | awk '/^Architecture:/{print $2}')" "amd64"
printf '%s' "$ctrl" | grep -q 'libgomp1' \
    && ok "depends on libgomp1" || bad "depends on libgomp1"
printf '%s' "$ctrl" | grep -q 'libc6 (>= 2.38)' \
    && ok "declares the glibc floor" || bad "declares the glibc floor"
printf '%s' "$ctrl" | grep -q 'libstdc++6 (>= 13.1)' \
    && ok "declares the libstdc++ floor" || bad "declares the libstdc++ floor"
# sd-cli and sd-server link the system OpenSSL for HTTPS downloads, and verify
# certificates against the store ca-certificates fills.
printf '%s' "$ctrl" | grep -E '^Depends:' | grep -q 'libssl3t64' \
    && ok "depends on libssl3t64" || bad "depends on libssl3t64"
printf '%s' "$ctrl" | grep -qE '^Recommends: ca-certificates$' \
    && ok "recommends ca-certificates" || bad "recommends ca-certificates"
# dpkg-deb leaves this unset unless the script computes it, and apt then
# reports no disk usage before installing.
size=$(printf '%s' "$ctrl" | awk '/^Installed-Size:/{print $2}')
case "$size" in
    [1-9]*) ok "Installed-Size is set to $size KiB" ;;
    *) bad "Installed-Size is set, got '${size:-unset}'" ;;
esac

echo "== the layout is right =="
contents=$(dpkg-deb -c "$deb")
for p in ./usr/lib/sd-cpp/sd-cli ./usr/lib/sd-cpp/sd-server \
         ./usr/bin/sd-cli ./usr/bin/sd-server \
         ./usr/share/doc/sd-cpp/ggml.txt \
         ./usr/share/doc/sd-cpp/stable-diffusion.cpp.txt \
         ./usr/share/doc/sd-cpp/libwebp.txt \
         ./usr/share/doc/sd-cpp/libwebm.txt \
         ./usr/share/doc/sd-cpp/copyright; do
    printf '%s\n' "$contents" | grep -q " $p" \
        && ok "ships $p" || bad "ships $p"
done

echo "== the licence texts do not stay in the payload directory =="
printf '%s\n' "$contents" | grep -qE '\./usr/lib/sd-cpp/[^ ]*\.txt' \
    && bad "licence text left in the payload" \
    || ok "licence text moved out of the payload"

echo "== the copyright file assigns the bundled libraries their own terms =="
# Files: * declares MIT, so without these stanzas the BSD-3-Clause libraries
# from the libwebp and libwebm submodules would be claimed as MIT.
copyright=$(dpkg-deb --fsys-tarfile "$deb" | tar -xO ./usr/share/doc/sd-cpp/copyright)
for want in 'Files: usr/lib/sd-cpp/libwebp\* usr/lib/sd-cpp/libsharpyuv\*' \
            'Files: usr/lib/sd-cpp/libwebm\*' \
            'License: BSD-3-Clause' \
            'as libwebp\.txt' 'as libwebm\.txt'; do
    printf '%s\n' "$copyright" | grep -q "$want" \
        && ok "copyright carries '$want'" || bad "copyright carries '$want'"
done

echo "== /usr/bin entries are relative symlinks =="
# Relative, so the package relocates and so $ORIGIN resolves through them.
link=$(printf '%s\n' "$contents" | awk '/ \.\/usr\/bin\/sd-cli ->/{print $NF}')
check "sd-cli target" "$link" "../lib/sd-cpp/sd-cli"
link=$(printf '%s\n' "$contents" | awk '/ \.\/usr\/bin\/sd-server ->/{print $NF}')
check "sd-server target" "$link" "../lib/sd-cpp/sd-server"

echo "== duplicate libraries collapse to symlinks =="
printf '%s\n' "$contents" | grep -q './usr/lib/sd-cpp/libwebp.so.7 -> libwebp.so.7.2.0' \
    && ok "soname is a symlink" || bad "soname is a symlink"
printf '%s\n' "$contents" | grep -q './usr/lib/sd-cpp/libwebp.so -> libwebp.so.7' \
    && ok "linker name is a symlink" || bad "linker name is a symlink"
printf '%s\n' "$contents" | grep -q './usr/lib/sd-cpp/libggml-base.so.0 -> libggml-base.so.0.19.0' \
    && ok "ggml soname is a symlink" || bad "ggml soname is a symlink"

echo "== unversioned objects are left alone =="
printf '%s\n' "$contents" | grep -qE '\./usr/lib/sd-cpp/libggml-cpu-haswell\.so ->' \
    && bad "cpu variant wrongly symlinked" || ok "cpu variant left as a real file"

echo "== an unrecognised executable fails the build =="
zip2="$work/extra.zip"
make_zip "$zip2"
extra=$(mktemp -d); printf '#!/bin/true\n' > "$extra/sd-bench"
( cd "$extra" && zip -qg "$zip2" sd-bench ); rm -rf "$extra"
out=$("$script" "$zip2" 0.0.829 "$work/out2" 2>&1)
check "exit status on an unknown binary" "$?" "1"
printf '%s' "$out" | grep -q 'sd-bench' \
    && ok "names the unrecognised binary" || bad "names the unrecognised binary"

echo "== the Vulkan backend is left to sd-cpp-vulkan =="
# The archive is one SD_VULKAN build, whose library carries the Vulkan
# kernels, so the backend itself arrives here too and must not ship twice.
zip9="$work/vulkan.zip"
make_zip "$zip9"
v=$(mktemp -d); printf 'vulkan backend\n' > "$v/libggml-vulkan.so"
( cd "$v" && zip -qg "$zip9" libggml-vulkan.so ); rm -rf "$v"
deb9=$("$script" "$zip9" 0.0.829 "$work/out9" 2>"$work/err9")
rc=$?
check "exit status on the Vulkan archive" "$rc" "0"
[ "$rc" -eq 0 ] || sed 's/^/       /' "$work/err9"
if [ -f "$deb9" ]; then
    listing=$(dpkg-deb -c "$deb9")
    printf '%s\n' "$listing" | grep -q 'libggml-vulkan' \
        && bad "backend left out of the base package" \
        || ok "backend left out of the base package"
else
    bad "backend left out of the base package"
fi

echo "== a missing expected tool fails the build =="
zip3="$work/missing.zip"
make_zip "$zip3"
zip -qd "$zip3" sd-server
"$script" "$zip3" 0.0.829 "$work/out3" >/dev/null 2>&1
check "exit status when sd-server is absent" "$?" "1"

echo "== a bad version is refused =="
"$script" "$zip_path" master-829 "$work/out4" >/dev/null 2>&1
check "exit status on a non-numeric version" "$?" "2"

echo "== differing duplicates are refused rather than silently linked =="
# Collapsing these would discard a real file, so the script must stop.
zip5="$work/diff.zip"
make_zip "$zip5"
d=$(mktemp -d); printf 'DIFFERENT CONTENT\n' > "$d/libwebp.so.7"
( cd "$d" && zip -qg "$zip5" libwebp.so.7 ); rm -rf "$d"
out=$("$script" "$zip5" 0.0.829 "$work/out5" 2>&1)
check "exit status when a soname copy differs" "$?" "1"
printf '%s' "$out" | grep -q 'libwebp.so.7' \
    && ok "names the differing file" || bad "names the differing file"

echo "== a missing upstream licence fails the build =="
# The paths here are numbered rather than named after the file, since the
# script prints its output path and a name in it would satisfy the grep below.
n=0
for name in stable-diffusion.cpp.txt ggml.txt libwebp.txt libwebm.txt; do
    n=$((n + 1))
    zip6="$work/nolicence-$n.zip"
    make_zip "$zip6"
    zip -qd "$zip6" "$name"
    out=$("$script" "$zip6" 0.0.829 "$work/out6-$n" 2>&1)
    check "exit status when $name is absent" "$?" "1"
    printf '%s' "$out" | grep -qF "$name" \
        && ok "names the missing $name" || bad "names the missing $name"
done

echo "== a missing archive is refused =="
"$script" "$work/nosuch.zip" 0.0.829 "$work/out7" >/dev/null 2>&1
check "exit status on a missing archive" "$?" "2"

echo "== wrong argument count is refused =="
"$script" "$zip_path" 0.0.829 >/dev/null 2>&1
check "exit status with two arguments" "$?" "2"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
