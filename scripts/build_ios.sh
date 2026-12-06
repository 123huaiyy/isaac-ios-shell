#!/usr/bin/env bash
# build_ios.sh -- Builds the 100% open-source Isaac-iOS shell IPA (arm64 iOS 16+)
# on macOS CI (GitHub Actions macos-15) using genuine Apple `xcodebuild archive`
# and exports .tbd cross-link stubs so the user's local machine can cross-compile
# Frameworks/libisaac_lifted.dylib without uploading any copyrighted game files.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/out/build_ios"
OUT_DIR="$ROOT_DIR/out"
APP_DIR="$BUILD_DIR/Payload/Isaac.app"
FW_DIR="$APP_DIR/Frameworks"
SDK_EXPORT="$OUT_DIR/ios-cross-sdk"

rm -rf "$BUILD_DIR" "$SDK_EXPORT"
mkdir -p "$BUILD_DIR/obj_lua" "$BUILD_DIR/obj_host" "$BUILD_DIR/Payload" "$SDK_EXPORT"

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
IOS_SDK_VER="$(xcrun --sdk iphoneos --show-sdk-version)"
IOS_SDK_BUILD="$(xcrun --sdk iphoneos --show-sdk-build-version || echo '22F76')"
CLANG="$(xcrun --sdk iphoneos --find clang)"
CLANGXX="$(xcrun --sdk iphoneos --find clang++)"
TAPI="$(xcrun --find tapi)"

echo "[ios] Xcode: $(xcodebuild -version | tr '\n' ' ')"
echo "[ios] SDK: $IOS_SDK (version=$IOS_SDK_VER build=$IOS_SDK_BUILD)"

COMMON_TARGET="-arch arm64 -isysroot $IOS_SDK -miphoneos-version-min=16.0"

echo "[ios] 1/6 Compiling Lua 5.3.3 (33 files, LUA_EXTRASPACE=4)..."
LUA_OBJS=()
PIDS=()
for src in "$ROOT_DIR"/runtime/lua-5.3.3/src/*.c; do
    base="$(basename "$src")"
    if [[ "$base" == "lua.c" || "$base" == "luac.c" ]]; then
        continue
    fi
    obj="$BUILD_DIR/obj_lua/${base%.c}.o"
    "$CLANG" $COMMON_TARGET -O2 -fPIC -w \
        -DLUA_USE_POSIX=1 \
        -I"$ROOT_DIR/runtime/lua-5.3.3/src" \
        -I"$ROOT_DIR/runtime/host/include" \
        -c "$src" -o "$obj" &
    PIDS+=($!)
    LUA_OBJS+=("$obj")
done
for p in "${PIDS[@]}"; do wait "$p"; done
echo "[ios]     Compiled ${#LUA_OBJS[@]} Lua objects."

echo "[ios] 2/6 Compiling libisaac_host.dylib (native GLES3 + AVAudioEngine + Lua + EOS Co-op)..."
HOST_OBJS=()
PIDS=()
for src in "$ROOT_DIR"/runtime/host/src/*.c; do
    base="$(basename "$src")"
    obj="$BUILD_DIR/obj_host/${base%.c}.o"
    "$CLANG" $COMMON_TARGET -O2 -fPIC -w \
        -DISAAC_NATIVE_GL=1 \
        -DISAAC_DUAL_DYLIB=1 \
        -DRECOMP_MEM_IDENTITY=0 \
        -DRECOMP_MEM_CHECK=0 \
        -DGLES_SILENCE_DEPRECATION=1 \
        -I"$ROOT_DIR/runtime/compat_include" \
        -I"$ROOT_DIR/runtime/host/include" \
        -I"$ROOT_DIR/runtime/lua-5.3.3/src" \
        -c "$src" -o "$obj" &
    PIDS+=($!)
    HOST_OBJS+=("$obj")
done
for src in "$ROOT_DIR"/runtime/host/src/*.mm; do
    base="$(basename "$src")"
    obj="$BUILD_DIR/obj_host/${base%.mm}.o"
    "$CLANGXX" $COMMON_TARGET -O2 -fPIC -fobjc-arc -w \
        -DISAAC_NATIVE_GL=1 \
        -DISAAC_DUAL_DYLIB=1 \
        -DRECOMP_MEM_IDENTITY=0 \
        -DRECOMP_MEM_CHECK=0 \
        -DGLES_SILENCE_DEPRECATION=1 \
        -I"$ROOT_DIR/runtime/compat_include" \
        -I"$ROOT_DIR/runtime/host/include" \
        -c "$src" -o "$obj" &
    PIDS+=($!)
    HOST_OBJS+=("$obj")
done
for p in "${PIDS[@]}"; do wait "$p"; done
echo "[ios]     Compiled ${#HOST_OBJS[@]} host runtime objects."

HOST_DYLIB="$BUILD_DIR/libisaac_host.dylib"
"$CLANGXX" $COMMON_TARGET -dynamiclib \
    -install_name "@rpath/libisaac_host.dylib" \
    -Wl,-rpath,@loader_path \
    -Wl,-rpath,@executable_path/Frameworks \
    -Wl,-headerpad,0x400 \
    "${LUA_OBJS[@]}" "${HOST_OBJS[@]}" \
    -framework OpenGLES \
    -framework AVFoundation \
    -framework AudioToolbox \
    -framework Foundation \
    -framework UIKit \
    -framework QuartzCore \
    -lc++ -lz -lm \
    -o "$HOST_DYLIB"

ls -lh "$HOST_DYLIB"

echo "[ios] 3/6 Generating .tbd cross-link stubs (libisaac_host.tbd + libSystem.B.tbd)..."
"$TAPI" stubify --filetype=tbd-v4 \
    -o "$SDK_EXPORT/libisaac_host.tbd" \
    "$HOST_DYLIB"
cp "$IOS_SDK/usr/lib/libSystem.B.tbd" "$SDK_EXPORT/libSystem.B.tbd"

nm -gU "$HOST_DYLIB" | awk '{print $3}' | sort -u > "$SDK_EXPORT/libisaac_host.exports.txt"
echo "[ios]     Exported $(wc -l < "$SDK_EXPORT/libisaac_host.exports.txt") symbols in libisaac_host.dylib"

echo "[ios] 4/6 Building genuine Xcode archive via xcodebuild (ZERO vtool, ZERO custom dylibs/OpenGLES/liblzma at launch)..."
python3 "$ROOT_DIR/scripts/gen_xcodeproj.py"

ARCHIVE_PATH="$BUILD_DIR/Isaac.xcarchive"
DERIVED_PATH="$BUILD_DIR/DerivedData"
xcodebuild archive \
    -project "$ROOT_DIR/Isaac.xcodeproj" \
    -scheme Isaac \
    -configuration Release \
    -sdk iphoneos \
    -arch arm64 \
    -archivePath "$ARCHIVE_PATH" \
    -derivedDataPath "$DERIVED_PATH" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    ONLY_ACTIVE_ARCH=NO

cp -R "$ARCHIVE_PATH/Products/Applications/Isaac.app" "$APP_DIR"
mkdir -p "$FW_DIR"
cp "$HOST_DYLIB" "$FW_DIR/libisaac_host.dylib"
chmod 755 "$APP_DIR/Isaac" "$FW_DIR/libisaac_host.dylib"

if [[ -d "$ROOT_DIR/runtime/rgon_mod" ]]; then
    cp -R "$ROOT_DIR/runtime/rgon_mod" "$APP_DIR/rgon_mod"
fi
[[ -f "$APP_DIR/PkgInfo" ]] || printf 'APPL????' > "$APP_DIR/PkgInfo"

echo "[ios]     Contents of xcodebuild Isaac.app:"
ls -la "$APP_DIR"
plutil -p "$APP_DIR/Info.plist" | head -n 60 || true

echo "[ios] 5/6 Pre-signing with ephemeral RSA-4096 CodeSign cert (SHA1+SHA256+CMS) for ZSign & SecuritySigner compatibility..."
SIGN_TMP="$(mktemp -d)"
TMP_KC="$SIGN_TMP/isaac_ci.keychain-db"
ORIG_KCS=()
while IFS= read -r kc; do
    kc="$(echo "$kc" | sed 's/^[[:space:]]*"//; s/"[[:space:]]*$//')"
    [[ -n "$kc" ]] && ORIG_KCS+=("$kc")
done < <(security list-keychains -d user)
cleanup_kc() {
    if [[ ${#ORIG_KCS[@]} -gt 0 ]]; then
        security list-keychains -d user -s "${ORIG_KCS[@]}" >/dev/null 2>&1 || true
    fi
    security delete-keychain "$TMP_KC" >/dev/null 2>&1 || true
    rm -rf "$SIGN_TMP"
}
trap cleanup_kc EXIT

cat > "$SIGN_TMP/ca.cnf" << 'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no
[dn]
CN = Isaac Local CA
O = Isaac Open Source
[v3_ca]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
EOF

cat > "$SIGN_TMP/leaf.cnf" << 'EOF'
[req]
distinguished_name = dn
prompt = no
[dn]
CN = Isaac Local CodeSign
O = Isaac Open Source
[ext]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

# 2-cert RSA-4096 chain produces SHA1+SHA256+CMS in LC_CODE_SIGNATURE so LiveContainer 3.8.14 ZSign
# overwrites IN-PLACE without calling ReallocCodeSignSpace() (which 4KiB-aligns __LINKEDIT.vmsize).
openssl genrsa -out "$SIGN_TMP/ca.key" 4096 2>/dev/null
openssl req -x509 -new -nodes -key "$SIGN_TMP/ca.key" -sha256 -days 3650 -config "$SIGN_TMP/ca.cnf" -out "$SIGN_TMP/ca.crt"
openssl genrsa -out "$SIGN_TMP/leaf.key" 4096 2>/dev/null
openssl req -new -key "$SIGN_TMP/leaf.key" -config "$SIGN_TMP/leaf.cnf" -out "$SIGN_TMP/leaf.csr"
openssl x509 -req -in "$SIGN_TMP/leaf.csr" -CA "$SIGN_TMP/ca.crt" -CAkey "$SIGN_TMP/ca.key" -CAcreateserial \
    -out "$SIGN_TMP/leaf.crt" -days 3650 -sha256 -extfile "$SIGN_TMP/leaf.cnf" -extensions ext 2>/dev/null

if ! openssl pkcs12 -export -legacy -out "$SIGN_TMP/sign.p12" \
        -inkey "$SIGN_TMP/leaf.key" -in "$SIGN_TMP/leaf.crt" -certfile "$SIGN_TMP/ca.crt" \
        -passout pass:ci_p12 2>/dev/null; then
    openssl pkcs12 -export -out "$SIGN_TMP/sign.p12" \
        -inkey "$SIGN_TMP/leaf.key" -in "$SIGN_TMP/leaf.crt" -certfile "$SIGN_TMP/ca.crt" \
        -passout pass:ci_p12
fi

security create-keychain -p ci_pass "$TMP_KC"
security set-keychain-settings -lut 21600 "$TMP_KC"
security unlock-keychain -p ci_pass "$TMP_KC"
security list-keychains -d user -s "$TMP_KC" "${ORIG_KCS[@]}"
security import "$SIGN_TMP/sign.p12" -k "$TMP_KC" -P ci_p12 -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k ci_pass "$TMP_KC" >/dev/null
CERT_HASH="$(openssl x509 -in "$SIGN_TMP/leaf.crt" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')"

echo "[ios]     Signing with ephemeral cert SHA1=$CERT_HASH (SHA1+SHA256+CMS)..."
codesign --force --sign "$CERT_HASH" --keychain "$TMP_KC" --timestamp=none \
    --digest-algorithm=sha1,sha256 "$FW_DIR/libisaac_host.dylib"
codesign --force --sign "$CERT_HASH" --keychain "$TMP_KC" --timestamp=none \
    --digest-algorithm=sha1,sha256 "$APP_DIR"
codesign -dvvv "$APP_DIR" 2>&1 | head -n 18 || true

echo "[ios] 6/6 Auditing genuine xcodebuild Mach-O headers, resources, and ZSign headroom..."
python3 - "$APP_DIR" "$APP_DIR/Isaac" "$FW_DIR/libisaac_host.dylib" << 'PYEOF'
import os, struct, sys

app_dir = sys.argv[1]
for req in ["Info.plist", "Assets.car", "LaunchScreen.storyboardc", "PkgInfo"]:
    p = os.path.join(app_dir, req)
    assert os.path.exists(p), f"Missing Xcode bundle artifact: {p}"
print("[AUDIT OK] Xcode bundle artifacts present: Info.plist, Assets.car, LaunchScreen.storyboardc, PkgInfo")

for path in sys.argv[2:]:
    data = open(path, "rb").read()
    magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, _ = struct.unpack_from("<IIIIIIII", data, 0)
    assert magic == 0xFEEDFACF, f"{path}: bad magic"
    off = 32
    seg_count = 0
    cf_seg_count = None
    text_off = None
    cs_off = cs_size = None
    sdk_ver = minos_ver = ntools = None
    stroff = None
    dylibs = []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x19:  # LC_SEGMENT_64
            seg_count += 1
            segname = data[off+8:off+24].split(b"\0", 1)[0].decode()
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", data, off+24)
            assert (vmsize & 0x3FFF) == 0, f"{path}: {segname}.vmsize={hex(vmsize)} NOT 16 KiB aligned!"
            if segname == "__TEXT":
                nsects = struct.unpack_from("<I", data, off+64)[0]
                for s in range(nsects):
                    so = off + 72 + s*80
                    if data[so:so+16].split(b"\0", 1)[0] == b"__text":
                        text_off = struct.unpack_from("<I", data, so+48)[0]
        elif cmd == 0x80000034:  # LC_DYLD_CHAINED_FIXUPS
            cfoff = struct.unpack_from("<I", data, off+8)[0]
            _, starts_off = struct.unpack_from("<II", data, cfoff)
            cf_seg_count = struct.unpack_from("<I", data, cfoff + starts_off)[0]
        elif cmd == 0x02:  # LC_SYMTAB
            stroff = struct.unpack_from("<I", data, off+16)[0]
        elif cmd == 0x1D:  # LC_CODE_SIGNATURE
            cs_off, cs_size = struct.unpack_from("<II", data, off+8)
        elif cmd == 0x32:  # LC_BUILD_VERSION
            _, minos_ver, sdk_ver, ntools = struct.unpack_from("<IIII", data, off+8)
        elif cmd in (0x0C, 0x80000018):  # LC_LOAD_DYLIB / WEAK
            name_off = struct.unpack_from("<I", data, off+8)[0]
            dname = data[off+name_off:off+cmdsize].split(b"\0", 1)[0].decode()
            dylibs.append(dname)
        off += cmdsize

    free_lc = text_off - (32 + sizeofcmds)
    assert cf_seg_count == seg_count, f"{path}: cf_seg_count={cf_seg_count} != seg_count={seg_count}"
    assert (stroff & 7) == 0, f"{path}: stroff={stroff} misaligned"
    assert cs_off is not None and cs_size is not None, f"{path}: missing LC_CODE_SIGNATURE!"
    assert free_lc >= 512, f"{path}: free_lc={free_lc} too small for LiveContainer"
    zsign_est = ((cs_off // 4096) + 1) * 52 + 5500
    assert cs_size > zsign_est, f"{path}: cs_size={cs_size} <= zsign_est={zsign_est}"
    print(f"[AUDIT OK] {path}")
    print(f"  size={len(data)} segs={seg_count} text_off=0x{text_off:x} free_lc={free_lc} stroff%8={stroff%8}")
    print(f"  minos={minos_ver>>16}.{(minos_ver>>8)&255} sdk={sdk_ver>>16}.{(sdk_ver>>8)&255} ntools={ntools}")
    print(f"  LC_CODE_SIGNATURE: off={cs_off} size={cs_size} (ZSign est ~{zsign_est}, headroom={cs_size - zsign_est:+d})")
    if path.endswith("/Isaac"):
        bad = [d for d in dylibs if "libisaac_host" in d or "liblzma" in d or "OpenGLES" in d]
        assert not bad, f"Isaac MUST NOT hard-link custom/lzma/OpenGLES dylibs at launch: {bad}"
        assert (sdk_ver >> 16) >= 18, f"Isaac sdk_ver={hex(sdk_ver)} should be >= 18.x!"
        assert ntools >= 1, f"Isaac LC_BUILD_VERSION should be native Xcode ld (ntools={ntools})"
        print(f"  Isaac LC_LOAD_DYLIB count={len(dylibs)} (ZERO custom dylibs, ZERO liblzma, ZERO OpenGLES!)")
PYEOF

rm -f "$OUT_DIR/Isaac-iOS-Shell-unsigned.ipa"
(cd "$BUILD_DIR" && zip -qry "$OUT_DIR/Isaac-iOS-Shell-unsigned.ipa" Payload)

ls -lh "$OUT_DIR/Isaac-iOS-Shell-unsigned.ipa"
echo "[ios] SUCCESS: Built genuine xcodebuild iOS shell IPA + cross-link SDK stubs!"
