#!/usr/bin/env bash
#
# ci-build-porting-libs.sh — Build native iOS static libraries required by
# scrcpy-app for CI (iphoneos/arm64 + iphonesimulator/arm64 on Apple Silicon).
#
# Idempotent: skips any library whose .a artifacts already exist in porting/libs
# (e.g., restored via GitHub Actions cache).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORTING_DIR="$REPO_ROOT/porting"
LIBS_DIR="$PORTING_DIR/libs"
TOOLCHAIN="$REPO_ROOT/ios-cmake/ios.toolchain.cmake"
JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 4)}"

# CMake 4.x compatibility for older submodule CMakeLists.txt (lz4/zstd/brotli/protobuf/libvncserver)
export CMAKE_POLICY_VERSION_MINIMUM=3.5

mkdir -p "$LIBS_DIR/iphoneos/arm64" "$LIBS_DIR/iphonesimulator/arm64" "$LIBS_DIR/include" "$LIBS_DIR/lib/pkgconfig"

log() {
    echo ""
    echo "================================================================"
    echo "==> $*"
    echo "================================================================"
}

# ----------------------------------------------------------------------------
# 1. OpenSSL (libssl.a, libcrypto.a)
# ----------------------------------------------------------------------------
if [[ ! -f "$LIBS_DIR/iphoneos/arm64/libssl.a" || ! -f "$LIBS_DIR/iphonesimulator/arm64/libssl.a" ]]; then
    log "Building OpenSSL (iphoneos/arm64 + iphonesimulator/arm64)"
    pushd "$REPO_ROOT/external/OpenSSL-for-iPhone" >/dev/null
    ./build-libssl.sh --disable-bitcode --targets="ios-cross-arm64 ios-sim-cross-arm64"
    cp -av ./bin/iPhoneOS*-arm64.sdk/lib/*.a "$LIBS_DIR/iphoneos/arm64/"
    cp -av ./bin/iPhoneSimulator*-arm64.sdk/lib/*.a "$LIBS_DIR/iphonesimulator/arm64/"
    cp -av ./include/openssl "$LIBS_DIR/include/"
    popd >/dev/null
else
    log "OpenSSL already cached, skipping"
fi

# ----------------------------------------------------------------------------
# 2. adb-mobile (libadb-full.a — iphoneos/arm64 + iphonesimulator/arm64)
# ----------------------------------------------------------------------------
ADB_ABI_STAMP="$LIBS_DIR/include/.adb_cxx17_abi_v1"
if [[ ! -f "$LIBS_DIR/iphoneos/arm64/libadb-full.a" || ! -f "$LIBS_DIR/iphonesimulator/arm64/libadb-full.a" || ! -f "$ADB_ABI_STAMP" ]]; then
    log "Building host protobuf 28.3 (with bundled abseil 20240722.0, C++17) for adb-mobile"
    ADB_DIR="$REPO_ROOT/external/adb-mobile"
    HOST_PB_PREFIX="$PORTING_DIR/build/host-protobuf-28.3"
    HOST_PB_BUILD="$PORTING_DIR/build/host-protobuf-build"

    # Always ensure protobuf v28.3 and abseil 20240722.0 tags exist in shallow submodule
    # (needed by both host protobuf build and adb-mobile's make-protobuf.sh).
    pushd "$ADB_DIR/external/protobuf" >/dev/null
    git checkout -- .
    git clean -fd
    git fetch --depth 1 origin refs/tags/v28.3:refs/tags/v28.3
    git checkout v28.3
    git submodule update --init --recursive --depth 1
    (cd third_party/abseil-cpp && git fetch --depth 1 origin refs/tags/20240722.0:refs/tags/20240722.0 && git checkout 20240722.0)
    popd >/dev/null

    if [[ ! -x "$HOST_PB_PREFIX/bin/protoc" ]]; then
        rm -rf "$HOST_PB_BUILD" "$HOST_PB_PREFIX"
        cmake -S "$ADB_DIR/external/protobuf" -B "$HOST_PB_BUILD" -G Ninja \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_CXX_STANDARD=17 \
            -DCMAKE_INSTALL_PREFIX="$HOST_PB_PREFIX" \
            -Dprotobuf_BUILD_TESTS=OFF \
            -Dprotobuf_BUILD_CONFORMANCE=OFF \
            -Dprotobuf_BUILD_EXAMPLES=OFF \
            -Dprotobuf_ABSL_PROVIDER=module \
            -DCMAKE_POLICY_VERSION_MINIMUM=3.5
        cmake --build "$HOST_PB_BUILD" -j"$JOBS"
        cmake --install "$HOST_PB_BUILD"
    fi

    # Keep host absl/base/options.h byte-identical to the submodule options.h
    # used when compiling iOS libprotobuf.a (C++17 std::string_view ABI).
    cp -f "$ADB_DIR/external/protobuf/third_party/abseil-cpp/absl/base/options.h" \
          "$HOST_PB_PREFIX/include/absl/base/options.h"
    grep "ABSL_OPTION_USE_STD_STRING_VIEW" "$HOST_PB_PREFIX/include/absl/base/options.h" || true

    export PATH="$HOST_PB_PREFIX/bin:$PATH"
    export CMAKE_PREFIX_PATH="$HOST_PB_PREFIX:${CMAKE_PREFIX_PATH:-}"
    protoc --version

    log "Building adb-mobile (iphoneos/arm64 + iphonesimulator/arm64)"
    mkdir -p "$ADB_DIR/output/iphoneos/arm64" "$ADB_DIR/output/iphonesimulator/arm64" "$ADB_DIR/output/include"
    make -C "$ADB_DIR" check-protobuf-version

    # Build zstd static lib directly with ZSTD_BUILD_PROGRAMS=OFF to avoid
    # CMake MACOSX_BUNDLE install error on iOS toolchain.
    build_zstd_ios() {
        local platform=$1
        local sdk=$2
        local arch=$3
        local zbuild="$PORTING_DIR/build/zstd-$platform"
        rm -rf "$zbuild"
        mkdir -p "$zbuild"
        cmake -S "$ADB_DIR/external/zstd/build/cmake" -B "$zbuild" -G "Unix Makefiles" \
            -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
            -DPLATFORM="$platform" \
            -DDEPLOYMENT_TARGET=15.0 \
            -DARCHS="$arch" \
            -DENABLE_BITCODE=OFF \
            -DCMAKE_BUILD_TYPE=Release \
            -DZSTD_BUILD_PROGRAMS=OFF \
            -DZSTD_BUILD_TESTS=OFF \
            -DZSTD_BUILD_SHARED=OFF \
            -DZSTD_BUILD_STATIC=ON
        cmake --build "$zbuild" --target libzstd_static -j"$JOBS"
        cp -av "$zbuild/lib/libzstd.a" "$ADB_DIR/output/$sdk/$arch/"
    }
    build_zstd_ios OS64 iphoneos arm64
    build_zstd_ios SIMULATORARM64 iphonesimulator arm64

    CPATH="$HOST_PB_PREFIX/include:/opt/homebrew/include" \
    make -C "$ADB_DIR/porting" \
        lz4/iphoneos/arm64 lz4/iphonesimulator/arm64 \
        brotli/iphoneos/arm64 brotli/iphonesimulator/arm64 \
        protobuf/iphoneos/arm64 protobuf/iphonesimulator/arm64 \
        adb/iphoneos/arm64 adb/iphonesimulator/arm64
    for sdk in iphoneos iphonesimulator; do
        for required in liblz4.a libzstd.a libbrotlidec-static.a libprotobuf.a liblibadb.a; do
            if [[ ! -f "$ADB_DIR/output/$sdk/arm64/$required" ]]; then
                echo "ERROR: Missing $ADB_DIR/output/$sdk/arm64/$required after adb-mobile build"
                ls -la "$ADB_DIR/output/$sdk/arm64/" || true
                exit 1
            fi
        done
    done
    rm -f "$ADB_DIR/output/iphoneos/arm64/libadb-full.a" "$ADB_DIR/output/iphonesimulator/arm64/libadb-full.a"
    libtool -static -o "$ADB_DIR/output/iphoneos/arm64/libadb-full.a" "$ADB_DIR/output/iphoneos/arm64/"*.a
    libtool -static -o "$ADB_DIR/output/iphonesimulator/arm64/libadb-full.a" "$ADB_DIR/output/iphonesimulator/arm64/"*.a
    cp -av "$ADB_DIR/porting/adb/include/"*.h "$ADB_DIR/output/include/"
    cp -av "$ADB_DIR/output/iphoneos/arm64/libadb-full.a" "$LIBS_DIR/iphoneos/arm64/"
    cp -av "$ADB_DIR/output/iphonesimulator/arm64/libadb-full.a" "$LIBS_DIR/iphonesimulator/arm64/"
    cp -av "$ADB_DIR/output/include/adb_public.h" "$LIBS_DIR/include/"
    touch "$ADB_ABI_STAMP"
    echo "Verifying ParseFromString ABI in libadb-full.a:"
    nm -u "$LIBS_DIR/iphonesimulator/arm64/libadb-full.a" | grep "ParseFromString" | head -n 5 || true
else
    log "adb-mobile already cached, skipping"
fi

# ----------------------------------------------------------------------------
# 3. SDL3 (libSDL3.a + SDL3 headers + sdl3.pc)
# ----------------------------------------------------------------------------
need_sdl_rebuild=0
if [[ ! -f "$LIBS_DIR/iphoneos/arm64/libSDL3.a" || ! -f "$LIBS_DIR/iphonesimulator/arm64/libSDL3.a" || ! -f "$LIBS_DIR/lib/pkgconfig/sdl3.pc" ]]; then
    need_sdl_rebuild=1
else
    for sdk in iphoneos iphonesimulator; do
        if ! strings "$LIBS_DIR/$sdk/arm64/libSDL3.a" 2>/dev/null | grep -q "SCRCPY_IOS_AUDIO_MIX_MODE"; then
            echo "Cached $LIBS_DIR/$sdk/arm64/libSDL3.a lacks SCRCPY_IOS_AUDIO_MIX_MODE patch; rebuilding SDL3..."
            need_sdl_rebuild=1
        fi
    done
fi

if [[ "$need_sdl_rebuild" -eq 1 ]]; then
    log "Building SDL3 (iphoneos/arm64 + iphonesimulator/arm64)"
    SDL_TAG="release-3.4.8"
    SDL_BUILD_DIR="$PORTING_DIR/build/libsdl"
    mkdir -p "$SDL_BUILD_DIR"
    pushd "$SDL_BUILD_DIR" >/dev/null

    rm -rf SDL-source
    git clone --depth 1 --branch "$SDL_TAG" https://github.com/libsdl-org/SDL.git SDL-source

    # Apply the exact same patches from porting/scripts/make-libsdl.sh
    python3 - <<'PY'
import re, pathlib
p = pathlib.Path("SDL-source/src/video/uikit/SDL_uikitview.m")
src = p.read_text()
pattern = re.compile(
    r"if \(@available\(iOS 13\.4, \*\)\) \{\s*"
    r"indirectPointerInteraction = \[\[UIPointerInteraction[^}]*?"
    r"indirectPointerRecognizer\.allowedTouchTypes = @\[@\(UITouchTypeIndirectPointer\)\];\s*"
    r"\[self addGestureRecognizer:indirectPointerRecognizer\];\s*\}",
    re.DOTALL,
)
new = pattern.sub("/* scrcpy-mobile: indirect-pointer path disabled */", src, count=1)
assert new != src, "SDL_uikitview patch site not found"
p.write_text(new)

p2 = pathlib.Path("SDL-source/src/render/metal/SDL_render_metal.m")
src2 = p2.read_text()
old = """            if (data.mtlcmdencoder != nil) {
                [data.mtlcmdencoder endEncoding];
            }

            DestroyAllPipelines(data.allpipelines, data.pipelinescount);"""
new2 = """            if (data.mtlcmdencoder != nil) {
                [data.mtlcmdencoder endEncoding];
            }
            /* scrcpy-mobile: commit any dangling command buffer */
            if (data.mtlcmdbuffer != nil) {
                [data.mtlcmdbuffer commit];
            }

            DestroyAllPipelines(data.allpipelines, data.pipelinescount);"""
assert src2.count(old) == 1, "METAL_DestroyRenderer patch site not found"
p2.write_text(src2.replace(old, new2))

p3 = pathlib.Path("SDL-source/src/audio/coreaudio/SDL_coreaudio.m")
src3 = p3.read_text()
old3 = """        if (category == AVAudioSessionCategoryPlayback ||
            category == AVAudioSessionCategoryPlayAndRecord) {
            options |= AVAudioSessionCategoryOptionDuckOthers;
        }"""
new3 = """        /* scrcpy-mobile: control iOS background audio coexistence via
           SCRCPY_IOS_AUDIO_MIX_MODE ("mix" default / "duck" / "solo")
           instead of unconditionally ducking other apps' audio. */
        if (category == AVAudioSessionCategoryPlayback ||
            category == AVAudioSessionCategoryPlayAndRecord) {
            const char *mix_mode = SDL_GetHint("SCRCPY_IOS_AUDIO_MIX_MODE");
            if (mix_mode && SDL_strcasecmp(mix_mode, "duck") == 0) {
                options |= AVAudioSessionCategoryOptionMixWithOthers |
                           AVAudioSessionCategoryOptionDuckOthers;
            } else if (mix_mode && SDL_strcasecmp(mix_mode, "solo") == 0) {
                options &= ~(AVAudioSessionCategoryOptionMixWithOthers |
                             AVAudioSessionCategoryOptionDuckOthers);
            } else {
                options |= AVAudioSessionCategoryOptionMixWithOthers;
                options &= ~AVAudioSessionCategoryOptionDuckOthers;
            }
        }"""
assert src3.count(old3) == 1, "SDL_coreaudio UpdateAudioSession DuckOthers patch site not found"
p3.write_text(src3.replace(old3, new3))
PY

    build_sdl_target() {
        local platform=$1
        local arch=$2
        local sdk=$3
        local tbuild="$SDL_BUILD_DIR/build-$platform"
        local tinstall="$SDL_BUILD_DIR/install-$platform"
        rm -rf "$tbuild" "$tinstall"
        mkdir -p "$tbuild"
        pushd "$tbuild" >/dev/null
        cmake -G "Unix Makefiles" \
            -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
            -DPLATFORM="$platform" \
            -DDEPLOYMENT_TARGET=15.0 \
            -DARCHS="$arch" \
            -DENABLE_BITCODE=OFF \
            -DSDL_SHARED=OFF \
            -DSDL_STATIC=ON \
            -DSDL_TEST_LIBRARY=OFF \
            -DSDL_TESTS=OFF \
            -DSDL_EXAMPLES=OFF \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_INSTALL_PREFIX="$tinstall" \
            -DCMAKE_C_FLAGS="-DCFRunLoopRunInMode=CFRunLoopRunInMode_fix" \
            -DENABLE_VISIBILITY=ON \
            ../SDL-source
        cmake --build . --config Release -j"$JOBS"
        cmake --install .
        cp -v "$tinstall/lib/libSDL3.a" "$LIBS_DIR/$sdk/$arch/"
        rm -rf "$LIBS_DIR/include/SDL3"
        cp -R "$tinstall/include/SDL3" "$LIBS_DIR/include/"
        if [[ "$platform" == "OS64" ]]; then
            sed "s|^prefix=.*|prefix=$LIBS_DIR|" "$tinstall/lib/pkgconfig/sdl3.pc" > "$LIBS_DIR/lib/pkgconfig/sdl3.pc"
            sed -i.bak "s|^libdir=.*|libdir=$LIBS_DIR/iphoneos/arm64|" "$LIBS_DIR/lib/pkgconfig/sdl3.pc"
            rm -f "$LIBS_DIR/lib/pkgconfig/sdl3.pc.bak"
        fi
        popd >/dev/null
    }

    build_sdl_target OS64 arm64 iphoneos
    build_sdl_target SIMULATORARM64 arm64 iphonesimulator
    popd >/dev/null
else
    log "SDL3 already cached, skipping"
fi

# ----------------------------------------------------------------------------
# 4. FFmpeg (libav*.a, libsw*.a)
# ----------------------------------------------------------------------------
if [[ ! -f "$LIBS_DIR/iphoneos/arm64/libavcodec.a" || ! -f "$LIBS_DIR/iphonesimulator/arm64/libavcodec.a" ]]; then
    log "Building FFmpeg n8.1.1 (iphoneos/arm64 + iphonesimulator/arm64)"
    FFMPEG_BUILD_DIR="$PORTING_DIR/build/ffmpeg"
    mkdir -p "$FFMPEG_BUILD_DIR"
    pushd "$FFMPEG_BUILD_DIR" >/dev/null

    rm -rf ffmpeg-source ffmpeg-iphoneos-arm64 ffmpeg-iphonesimulator-arm64
    git clone --depth 1 --branch n8.1.1 https://github.com/FFmpeg/FFmpeg.git ffmpeg-source

    pushd ffmpeg-source >/dev/null
    cat > h264_patch.diff << 'EOF'
--- a/libavcodec/h264_slice.c
+++ b/libavcodec/h264_slice.c
@@ -811,7 +811,7 @@ static enum AVPixelFormat get_pixel_format(H264Context *h, int force_callback)
         break;
     case 10:
 #if CONFIG_H264_VIDEOTOOLBOX_HWACCEL
-        if (h->avctx->colorspace != AVCOL_SPC_RGB)
+        // if (h->avctx->colorspace != AVCOL_SPC_RGB)
             *fmt++ = AV_PIX_FMT_VIDEOTOOLBOX;
 #endif
 #if CONFIG_H264_VULKAN_HWACCEL
@@ -873,7 +873,7 @@ static enum AVPixelFormat get_pixel_format(H264Context *h, int force_callback)
         *fmt++ = AV_PIX_FMT_CUDA;
 #endif
 #if CONFIG_H264_VIDEOTOOLBOX_HWACCEL
-        if (h->avctx->colorspace != AVCOL_SPC_RGB)
+        // if (h->avctx->colorspace != AVCOL_SPC_RGB)
             *fmt++ = AV_PIX_FMT_VIDEOTOOLBOX;
 #endif
EOF
    patch -p1 < h264_patch.diff || echo "Patch already applied or offset changed, continuing..."
    popd >/dev/null

    build_ffmpeg_target() {
        local target=$1
        local arch=$2
        local sdk=$3
        local min_ver=$4
        local src_dir="$FFMPEG_BUILD_DIR/ffmpeg-$target"
        local prefix_dir="$FFMPEG_BUILD_DIR/$target"

        cp -R "$FFMPEG_BUILD_DIR/ffmpeg-source" "$src_dir"
        mkdir -p "$prefix_dir"
        pushd "$src_dir" >/dev/null

        local ver_flag="-miphoneos-version-min=$min_ver"
        if [[ "$sdk" == "iphonesimulator" ]]; then
            ver_flag="-mios-simulator-version-min=$min_ver"
        fi

        ./configure \
            --enable-cross-compile \
            --disable-debug \
            --disable-doc \
            --disable-programs \
            --enable-pic \
            --disable-audiotoolbox \
            --disable-sdl2 \
            --disable-libxcb \
            --target-os=darwin \
            --arch="$arch" \
            --cc="xcrun -sdk $sdk clang" \
            --as="gas-preprocessor.pl -arch $arch -- xcrun -sdk $sdk clang" \
            --extra-cflags="-arch $arch $ver_flag" \
            --extra-ldflags="-arch $arch $ver_flag" \
            --prefix="$prefix_dir"

        make -j"$JOBS"
        make install

        find "$prefix_dir/lib" -name "*.a" -exec cp -v {} "$LIBS_DIR/$sdk/$arch/" \;
        cp -R "$prefix_dir/include/." "$LIBS_DIR/include/"

        if [[ "$sdk" == "iphoneos" && -d "$prefix_dir/lib/pkgconfig" ]]; then
            cp -av "$prefix_dir/lib/pkgconfig/"*.pc "$LIBS_DIR/lib/pkgconfig/"
        fi
        popd >/dev/null
    }

    build_ffmpeg_target "iphoneos-arm64" "arm64" "iphoneos" "15.0"
    build_ffmpeg_target "iphonesimulator-arm64" "arm64" "iphonesimulator" "15.0"
    popd >/dev/null
else
    log "FFmpeg already cached, skipping"
fi

# ----------------------------------------------------------------------------
# 5. libvncclient (libvncclient.a — disable host gcrypt/jpeg/lzo auto-detect)
# ----------------------------------------------------------------------------
need_vnc_rebuild=0
for sdk in iphoneos iphonesimulator; do
    vnc_a="$LIBS_DIR/$sdk/arm64/libvncclient.a"
    if [[ ! -f "$vnc_a" ]]; then
        need_vnc_rebuild=1
    elif nm -u "$vnc_a" 2>/dev/null | grep -Eq "_(gcry_cipher_close|jpeg_CreateDecompress|lzo1x_decompress_safe)"; then
        echo "Cached $vnc_a references unavailable host libs (gcrypt/jpeg/lzo); rebuilding cleanly..."
        need_vnc_rebuild=1
    fi
done

if [[ "$need_vnc_rebuild" -eq 1 ]]; then
    log "Building libvncclient (iphoneos/arm64 + iphonesimulator/arm64, OpenSSL + bundled miniLZO)"
    VNC_SRC="$REPO_ROOT/external/libvncserver"
    cp -av "$PORTING_DIR/cmake/CMakeLists.vncserver.txt" "$VNC_SRC/CMakeLists.txt"
    for entry in iphoneos/arm64:OS64 iphonesimulator/arm64:SIMULATORARM64; do
        target_name="${entry%%:*}"
        platform="${entry##*:}"
        vbuild="$VNC_SRC/build-$platform"
        rm -rf "$vbuild"
        mkdir -p "$vbuild"
        pushd "$vbuild" >/dev/null
        cmake "$VNC_SRC" \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
            -DPLATFORM="$platform" \
            -DDEPLOYMENT_TARGET=15.0 \
            -DENABLE_BITCODE=OFF \
            -DBUILD_SHARED_LIBS=OFF \
            -DWITH_OPENSSL=ON \
            -DWITH_GNUTLS=OFF \
            -DWITH_GCRYPT=OFF \
            -DWITH_JPEG=OFF \
            -DWITH_LZO=OFF \
            -DWITH_PNG=OFF \
            -DWITH_SDL=OFF \
            -DWITH_GTK=OFF \
            -DWITH_LIBSSH2=OFF \
            -DWITH_SYSTEMD=OFF \
            -DWITH_FFMPEG=OFF \
            -DWITH_SASL=OFF \
            -DWITH_EXAMPLES=OFF \
            -DWITH_TESTS=OFF
        cmake --build . --target vncclient -j"$JOBS"
        cp -av rfb "$LIBS_DIR/include/"
        cp -av "$VNC_SRC/rfb" "$LIBS_DIR/include/"
        cp -av libvncclient.a "$LIBS_DIR/$target_name/"
        popd >/dev/null
    done
else
    log "libvncclient already cached and clean, skipping"
fi

# ----------------------------------------------------------------------------
# 6. libtsnet-forwarder (Go c-archive)
# ----------------------------------------------------------------------------
if [[ ! -f "$LIBS_DIR/iphoneos/arm64/libtsnet-forwarder.a" || ! -f "$LIBS_DIR/iphonesimulator/arm64/libtsnet-forwarder.a" ]]; then
    log "Building libtsnet-forwarder (iphoneos/arm64 + iphonesimulator/arm64)"
    pushd "$PORTING_DIR/libtsnet" >/dev/null
    if [[ ! -f go.mod ]]; then
        go mod init me.wsen.scrcpy-tsnet
        go get tailscale.com@v1.84.1
        go mod tidy
    fi
    make build-iphoneos-arm64
    make build-iphonesimulator-arm64
    cp -av build/iphoneos/arm64/libtsnet-forwarder.a "$LIBS_DIR/iphoneos/arm64/"
    cp -av build/iphonesimulator/arm64/libtsnet-forwarder.a "$LIBS_DIR/iphonesimulator/arm64/"
    cp -av build/include/libtsnet-forwarder.h "$LIBS_DIR/include/"
    popd >/dev/null
else
    log "libtsnet-forwarder already cached, skipping"
fi

# ----------------------------------------------------------------------------
# 7. scrcpy meson config + libscrcpy.a
# ----------------------------------------------------------------------------
if [[ ! -f "$LIBS_DIR/iphoneos/arm64/libscrcpy.a" || ! -f "$LIBS_DIR/iphonesimulator/arm64/libscrcpy.a" || ! -f "$REPO_ROOT/scrcpy/x/app/config.h" ]]; then
    log "Configuring scrcpy (meson) and building libscrcpy.a"
    pushd "$REPO_ROOT/scrcpy" >/dev/null
    MESON_ARGS=(setup x --buildtype=release --strip -Db_lto=true -Dusb=false -Dcompile_server=false)
    if [[ -d x ]]; then
        MESON_ARGS=(setup x --reconfigure --buildtype=release --strip -Db_lto=true -Dusb=false -Dcompile_server=false)
    fi
    PKG_CONFIG_PATH="$LIBS_DIR/lib/pkgconfig:${PKG_CONFIG_PATH:-}" meson "${MESON_ARGS[@]}"
    popd >/dev/null

    pushd "$PORTING_DIR" >/dev/null
    for target in iphoneos/arm64:OS64 iphonesimulator/arm64:SIMULATORARM64; do
        target="$target" output_dir="$LIBS_DIR" bash scripts/make-scrcpy.sh
    done
    cp -v include/*.h "$LIBS_DIR/include/"
    popd >/dev/null
else
    log "libscrcpy already cached, skipping"
fi

log "All native porting libraries ready!"
ls -lh "$LIBS_DIR/iphoneos/arm64/"
ls -lh "$LIBS_DIR/iphonesimulator/arm64/"
