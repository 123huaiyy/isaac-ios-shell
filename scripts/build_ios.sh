#!/usr/bin/env bash
# build_ios.sh -- Builds the 100% open-source Isaac-iOS shell IPA (arm64 iOS 16+)
# on macOS CI (GitHub Actions macos-15) and exports .tbd cross-link stubs so the
# user's local machine can cross-compile Frameworks/libisaac_lifted.dylib without
# ever uploading any copyrighted game binaries or assets.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/out/build_ios"
OUT_DIR="$ROOT_DIR/out"
APP_DIR="$BUILD_DIR/Payload/Isaac.app"
FW_DIR="$APP_DIR/Frameworks"
SDK_EXPORT="$OUT_DIR/ios-cross-sdk"

rm -rf "$BUILD_DIR" "$SDK_EXPORT"
mkdir -p "$BUILD_DIR/obj_lua" "$BUILD_DIR/obj_host" "$BUILD_DIR/obj_app" "$FW_DIR" "$SDK_EXPORT"

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CLANG="$(xcrun --sdk iphoneos --find clang)"
CLANGXX="$(xcrun --sdk iphoneos --find clang++)"
SWIFTC="$(xcrun --sdk iphoneos --find swiftc)"
TAPI="$(xcrun --find tapi)"

echo "[ios] SDK: $IOS_SDK"
echo "[ios] clang: $CLANG"
echo "[ios] swiftc: $SWIFTC"

COMMON_TARGET="-arch arm64 -isysroot $IOS_SDK -miphoneos-version-min=16.0"

echo "[ios] 1/5 Compiling Lua 5.3.3 (33 files, LUA_EXTRASPACE=4)..."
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

echo "[ios] 2/5 Compiling libisaac_host.dylib (native GLES3 + AVAudioEngine + Lua + EOS Co-op)..."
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

"$CLANGXX" $COMMON_TARGET -dynamiclib \
    -install_name "@rpath/libisaac_host.dylib" \
    -Wl,-rpath,@loader_path \
    -Wl,-rpath,@executable_path/Frameworks \
    "${LUA_OBJS[@]}" "${HOST_OBJS[@]}" \
    -framework OpenGLES \
    -framework AVFoundation \
    -framework AudioToolbox \
    -framework Foundation \
    -framework UIKit \
    -framework QuartzCore \
    -lc++ -lz -lm \
    -o "$FW_DIR/libisaac_host.dylib"

ls -lh "$FW_DIR/libisaac_host.dylib"

echo "[ios] 3/5 Generating .tbd cross-link stubs (libisaac_host.tbd + libSystem.B.tbd)..."
"$TAPI" stubify --filetype=tbd-v4 \
    -o "$SDK_EXPORT/libisaac_host.tbd" \
    "$FW_DIR/libisaac_host.dylib"
cp "$IOS_SDK/usr/lib/libSystem.B.tbd" "$SDK_EXPORT/libSystem.B.tbd"

# Also dump exported symbol list for fast local verification
nm -gU "$FW_DIR/libisaac_host.dylib" | awk '{print $3}' | sort -u > "$SDK_EXPORT/libisaac_host.exports.txt"
echo "[ios]     Exported $(wc -l < "$SDK_EXPORT/libisaac_host.exports.txt") symbols in libisaac_host.dylib"

echo "[ios] 4/5 Compiling SwiftUI / UIKit / SwiftSteam / AutoCompat / Bridge app..."
APP_C_OBJS=()

compile_app_c() {
    local src="$1"
    local out="$2"
    shift 2
    "$CLANG" $COMMON_TARGET -O2 -w "$@" -c "$src" -o "$out"
    APP_C_OBJS+=("$out")
}

compile_app_c "$ROOT_DIR/native/IsaacZipArchive.c" "$BUILD_DIR/obj_app/IsaacZipArchive.o" -I"$ROOT_DIR/native"
compile_app_c "$ROOT_DIR/native/workshop/SwiftSteam/chunk_zip.c" "$BUILD_DIR/obj_app/chunk_zip.o" -I"$ROOT_DIR/native/workshop/SwiftSteam"
compile_app_c "$ROOT_DIR/native/workshop/SwiftSteam/lzma_shim.c" "$BUILD_DIR/obj_app/lzma_shim.o" -I"$ROOT_DIR/native/workshop/SwiftSteam"
compile_app_c "$ROOT_DIR/native/workshop/SwiftSteam/zstd_edu.c" "$BUILD_DIR/obj_app/zstd_edu.o" -I"$ROOT_DIR/native/workshop/SwiftSteam"
compile_app_c "$ROOT_DIR/native/SVDownloader.m" "$BUILD_DIR/obj_app/SVDownloader.o" -fobjc-arc -I"$ROOT_DIR/native"

"$CLANGXX" $COMMON_TARGET -O2 -fobjc-arc -w \
    -I"$ROOT_DIR/native" \
    -c "$ROOT_DIR/native/IsaacNativeBridge.mm" \
    -o "$BUILD_DIR/obj_app/IsaacNativeBridge.o"
APP_C_OBJS+=("$BUILD_DIR/obj_app/IsaacNativeBridge.o")

SWIFT_SRCS=()
while IFS= read -r f; do
    SWIFT_SRCS+=("$f")
done < <(find "$ROOT_DIR/native" -name '*.swift' | sort)
echo "[ios]     Compiling ${#SWIFT_SRCS[@]} Swift files..."

"$SWIFTC" \
    -target arm64-apple-ios16.0 \
    -sdk "$IOS_SDK" \
    -O \
    -parse-as-library \
    -import-objc-header "$ROOT_DIR/native/IsaacBridgingHeader.h" \
    -Xcc -I"$ROOT_DIR/native" \
    -Xcc -I"$ROOT_DIR/native/workshop/SwiftSteam" \
    "${SWIFT_SRCS[@]}" \
    "${APP_C_OBJS[@]}" \
    -L"$FW_DIR" -lisaac_host \
    -Xlinker -rpath -Xlinker @loader_path/Frameworks \
    -Xlinker -rpath -Xlinker @executable_path/Frameworks \
    -framework UIKit \
    -framework SwiftUI \
    -framework Foundation \
    -framework QuartzCore \
    -framework GameController \
    -framework CoreHaptics \
    -framework WebKit \
    -framework Security \
    -framework Network \
    -framework UniformTypeIdentifiers \
    -framework OpenGLES \
    -framework AVFoundation \
    -lz -llzma -lc++ \
    -o "$APP_DIR/Isaac"

ls -lh "$APP_DIR/Isaac"

echo "[ios] 5/5 Packaging Payload/Isaac.app -> out/Isaac-iOS-Shell-unsigned.ipa..."
cp "$ROOT_DIR/native/Info.plist" "$APP_DIR/Info.plist"
printf 'APPL????' > "$APP_DIR/PkgInfo"
if [[ -d "$ROOT_DIR/runtime/rgon_mod" ]]; then
    cp -R "$ROOT_DIR/runtime/rgon_mod" "$APP_DIR/rgon_mod"
fi

rm -f "$OUT_DIR/Isaac-iOS-Shell-unsigned.ipa"
(cd "$BUILD_DIR" && zip -qry "$OUT_DIR/Isaac-iOS-Shell-unsigned.ipa" Payload)

ls -lh "$OUT_DIR/Isaac-iOS-Shell-unsigned.ipa"
echo "[ios] SUCCESS: Built unsigned iOS shell IPA + cross-link SDK stubs!"
