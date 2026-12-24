#!/bin/bash
# Build SDL3 3.4.8 as a static library for three iOS ABIs via CMake +
# ios.toolchain.cmake. The previous SDL2 script drove xcodebuild against
# SDL's bundled Xcode project; SDL3 only ships a framework target there, so
# the project no longer has a "Static Library-iOS" scheme and we have to use
# the CMake path.
#
# OUTPUT comes in from the porting Makefile.

set -e;
set -x;

SDL_TAG=release-3.4.8
DEPLOYMENT_TARGET=15.0

OUTPUT=$(cd "$OUTPUT" && pwd);
TOOLCHAIN="$(cd "$(dirname "$0")/.." && pwd)/../ios-cmake/ios.toolchain.cmake"
BUILD_DIR="$PWD/build/libsdl";
mkdir -p "$BUILD_DIR";
cd "$BUILD_DIR";

# Fetch a clean source tree per build.
rm -rf SDL-source
git clone --depth 1 --branch "$SDL_TAG" https://github.com/libsdl-org/SDL.git SDL-source

# Disable the iOS UITouchTypeIndirectPointer recognizer/interaction path so
# SDL3 falls back to plain touch handling. This is the same intent as the
# original SDL2 patch, but the SDL3 site is different: SDL3 creates both a
# UIPointerInteraction and a UIHoverGestureRecognizer wrapped in an
# `if (@available(iOS 13.4, *))` block. The SDL2-style sed of
# `UITouchTypeIndirectPointer -> UITouchTypeIndirectPointer+1000`
# survives the recognizer-creation line but then trips
# `-[UIHoverGestureRecognizer setAllowedTouchTypes:]`'s strict validator
# (UITouchType in (0..3)) at runtime with a fatal NSException.
# Replace the entire `if (@available(iOS 13.4, *)) { ... }` block with a
# no-op so the indirect-pointer path is never set up.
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
assert new != src, "patch site not found"
p.write_text(new)
PY

# METAL_DestroyRenderer dealloc's an UNCOMMITTED command buffer when the
# renderer is destroyed between a draw and the next RenderPresent (the Metal
# backend keeps one open encoder/buffer across RunCommandQueue calls and only
# RenderPresent commits it). That's exactly what happens when scrcpy's event
# loop exits on device disconnect mid-frame: sc_screen_destroy →
# SDL_DestroyRenderer → MTLDebugCommandBuffer assertion "MTLCommandBuffer is
# in an invalid status when being destroyed" (SIGABRT under Metal API
# validation; undefined behaviour in release). Commit the dangling buffer
# after ending its encoder.
python3 - <<'PY'
import pathlib
p = pathlib.Path("SDL-source/src/render/metal/SDL_render_metal.m")
src = p.read_text()
old = """            if (data.mtlcmdencoder != nil) {
                [data.mtlcmdencoder endEncoding];
            }

            DestroyAllPipelines(data.allpipelines, data.pipelinescount);"""
new = """            if (data.mtlcmdencoder != nil) {
                [data.mtlcmdencoder endEncoding];
            }
            /* scrcpy-mobile: commit any dangling command buffer; destroying
               one that was never committed trips Metal API validation. */
            if (data.mtlcmdbuffer != nil) {
                [data.mtlcmdbuffer commit];
            }

            DestroyAllPipelines(data.allpipelines, data.pipelinescount);"""
assert src.count(old) == 1, "METAL_DestroyRenderer patch site not found"
p.write_text(src.replace(old, new))
PY

# Replace unconditional AVAudioSessionCategoryOptionDuckOthers in SDL3 CoreAudio
# with a configurable hint SCRCPY_IOS_AUDIO_MIX_MODE ("mix" default / "duck" / "solo")
# so enabling remote audio does not lower iPhone background music volume by default.
python3 - <<'PY'
import pathlib
p = pathlib.Path("SDL-source/src/audio/coreaudio/SDL_coreaudio.m")
src = p.read_text()
old = """        if (category == AVAudioSessionCategoryPlayback ||
            category == AVAudioSessionCategoryPlayAndRecord) {
            options |= AVAudioSessionCategoryOptionDuckOthers;
        }"""
new = """        /* scrcpy-mobile: control iOS background audio coexistence via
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
assert src.count(old) == 1, "SDL_coreaudio UpdateAudioSession DuckOthers patch site not found"
p.write_text(src.replace(old, new))
PY

# NOTE: dropped two SDL2-era patches that no longer apply:
#  - SDL_UpdateCommandGeneration injection in SDL_render.c — SDL3 already
#    bumps render_command_generation internally in FlushRenderCommands().
#  - ENABLE_GCKEYBOARD / ENABLE_GCMOUSE macro sed — those macros are gone in
#    SDL3 (Game Controller integration is function-based now); if these end
#    up interfering with touch we'll add an SDL_SetHint call from the app.

build_target() {
    local platform=$1   # OS64 | SIMULATORARM64 | SIMULATOR64
    local arch=$2       # arm64 | x86_64
    local sdk=$3        # iphoneos | iphonesimulator

    local target_build="$BUILD_DIR/build-$platform"
    local install_dir="$BUILD_DIR/install-$platform"

    echo "=> Building SDL3 for $platform / $arch ($sdk)..";

    rm -rf "$target_build" "$install_dir"
    mkdir -p "$target_build"
    cd "$target_build"

    cmake -G "Unix Makefiles" \
        -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
        -DPLATFORM="$platform" \
        -DDEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
        -DARCHS="$arch" \
        -DENABLE_BITCODE=OFF \
        -DSDL_SHARED=OFF \
        -DSDL_STATIC=ON \
        -DSDL_TEST_LIBRARY=OFF \
        -DSDL_TESTS=OFF \
        -DSDL_EXAMPLES=OFF \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$install_dir" \
        -DCMAKE_C_FLAGS="-DCFRunLoopRunInMode=CFRunLoopRunInMode_fix" \
        -DENABLE_VISIBILITY=ON \
        ../SDL-source
    # ^ ENABLE_VISIBILITY=ON stops ios.toolchain.cmake from forcing
    #   -fvisibility=hidden onto every object (its default). SDL2 exported
    #   everything, and our app relies on that: VNCClient.framework is the
    #   single SDL owner and re-exports SDL's Obj-C classes
    #   (SDLUIKitDelegate, SDL_uikitviewcontroller, ...) to the main app, so
    #   app-side categories (capsule menu, keyboard toolbar, postFinishLaunch
    #   hijack) attach to the one true class. The hidden default made those
    #   classes 'private external', forcing the app to link a second SDL copy
    #   — splitting every SDL class in two and breaking all of the above in
    #   VNC mode.

    cmake --build . --config Release -j"${JOBS:-4}"
    cmake --install .

    # Place the static lib in the same per-ABI layout as the rest of porting/libs.
    local out_lib_dir="$OUTPUT/$sdk/$arch"
    mkdir -p "$out_lib_dir"
    cp -v "$install_dir/lib/libSDL3.a" "$out_lib_dir/"

    # Headers (only need to copy once; all ABIs share the same API).
    mkdir -p "$OUTPUT/include"
    rm -rf "$OUTPUT/include/SDL3"
    cp -rv "$install_dir/include/SDL3" "$OUTPUT/include/"

    # On the OS64 (real-device arm64) pass, also stage a pkg-config file so
    # scrcpy's host meson setup can satisfy its dependency('sdl3', ...) check
    # purely against our staged tree. The pkg-config file's prefix is rewritten
    # to point at $OUTPUT so it is location-independent.
    if [ "$platform" = "OS64" ]; then
        mkdir -p "$OUTPUT/lib/pkgconfig"
        sed "s|^prefix=.*|prefix=$OUTPUT|" \
            "$install_dir/lib/pkgconfig/sdl3.pc" \
            > "$OUTPUT/lib/pkgconfig/sdl3.pc"
        # The .a we want pkg-config to advertise lives under iphoneos/arm64,
        # not the default lib/. Override libdir for that.
        sed -i.bak "s|^libdir=.*|libdir=$OUTPUT/iphoneos/arm64|" \
            "$OUTPUT/lib/pkgconfig/sdl3.pc"
        rm -f "$OUTPUT/lib/pkgconfig/sdl3.pc.bak"
    fi

    cd "$BUILD_DIR"
}

build_target OS64           arm64  iphoneos
build_target SIMULATORARM64 arm64  iphonesimulator
build_target SIMULATOR64    x86_64 iphonesimulator

echo "SDL3 build completed!"
ls -la "$OUTPUT"/iphoneos/arm64/libSDL3.a \
       "$OUTPUT"/iphonesimulator/arm64/libSDL3.a \
       "$OUTPUT"/iphonesimulator/x86_64/libSDL3.a
