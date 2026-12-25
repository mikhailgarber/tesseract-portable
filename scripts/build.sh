#!/usr/bin/env bash
set -euo pipefail

: "${TARGET:?TARGET is required}"

readonly root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly vcpkg_root="${VCPKG_ROOT:-$root_dir/.vcpkg}"
if ! command -v jq >/dev/null 2>&1; then
    printf 'jq is required to read the Tesseract port version and the vcpkg baseline\n' >&2
    exit 1
fi
readonly tesseract_version="$(jq -er '.version' "$root_dir/overlay-ports/tesseract/vcpkg.json")"
# The vcpkg checkout is the baseline commit, so a refresh moves both together.
export VCPKG_COMMIT="${VCPKG_COMMIT:-$(jq -er '."default-registry".baseline' "$root_dir/vcpkg-configuration.json")}"
if [[ ! "$VCPKG_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
    printf 'invalid vcpkg commit: %s\n' "$VCPKG_COMMIT" >&2
    exit 1
fi

# A release build takes its build number from the tag, v<tesseract version>_<build>.
build_number="${BUILD_NUMBER:-1}"
if [[ -n "${RELEASE_TAG:-}" ]]; then
    if [[ ! "$RELEASE_TAG" =~ ^v${tesseract_version//./\\.}_([1-9][0-9]*)$ ]]; then
        printf 'release tag %s does not match v%s_<build>\n' "$RELEASE_TAG" "$tesseract_version" >&2
        exit 1
    fi
    build_number="${BASH_REMATCH[1]}"
fi
readonly build_number
readonly output_dir="${OUTPUT_DIR:-$root_dir/dist}"
readonly testdata="${TESTDATA:-$root_dir/.test-data/eng.traineddata}"

if [[ ! -d "$vcpkg_root/.git" ]]; then
    git init "$vcpkg_root"
    git -C "$vcpkg_root" remote add origin https://github.com/microsoft/vcpkg.git
fi
git -C "$vcpkg_root" fetch --depth 1 origin "$VCPKG_COMMIT"
git -C "$vcpkg_root" checkout --force FETCH_HEAD

case "$(uname -s)" in
    MINGW*|MSYS*)
        cmd.exe //c "$(cygpath -w "$vcpkg_root")\\bootstrap-vcpkg.bat" -disableMetrics
        vcpkg_exe="$vcpkg_root/vcpkg.exe"
        executable="tesseract.exe"
        ;;
    *)
        "$vcpkg_root/bootstrap-vcpkg.sh" -disableMetrics
        vcpkg_exe="$vcpkg_root/vcpkg"
        executable="tesseract"
        ;;
esac

if [[ "${GITHUB_ACTIONS:-}" == 'true' ]]; then
    # No binary cache in CI: every published binary is built from source in its own run.
    export VCPKG_BINARY_SOURCES="clear"
else
    export VCPKG_BINARY_SOURCES="${VCPKG_BINARY_SOURCES:-clear;files,$HOME/.cache/vcpkg,readwrite}"
fi
if [[ "$(uname -s)" == Darwin ]]; then
    # Without SDKROOT, Apple's compiler wrapper searches /usr/local/include before vcpkg's
    # headers. On Intel Macs those are Homebrew's, which do not match the libraries linked here.
    SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
    export SDKROOT
fi
"$vcpkg_exe" install --triplet "$TARGET" --x-manifest-root "$root_dir"

# Fails if a package was compiled with headers from outside vcpkg (macOS; ninja's record of
# the headers each file used).
check_headers() {
    local build_dir headers foreign checked=false
    for build_dir in "$vcpkg_root"/buildtrees/*/"$TARGET-rel"; do
        [[ -f "$build_dir/build.ninja" ]] || continue
        headers="$(ninja -C "$build_dir" -t deps)"
        foreign="$(grep -oE '(/usr/local|/opt/homebrew|/Library/Frameworks)/[^ ]+' <<<"$headers" | sort -u || true)"
        if [[ -n "$foreign" ]]; then
            printf 'headers from outside vcpkg used in %s:\n%s\n' "$build_dir" "$foreign" >&2
            return 1
        fi
        if grep -q "/vcpkg_installed/$TARGET/include/jpeglib.h" <<<"$headers"; then checked=true; fi
    done
    if [[ "$checked" == false ]]; then
        printf 'no record of the headers used under %s/buildtrees\n' "$vcpkg_root" >&2
        return 1
    fi
}

binary="$root_dir/vcpkg_installed/$TARGET/tools/tesseract/$executable"
if [[ "$(uname -s)" == Darwin ]]; then
    # Elsewhere packages may come from the binary cache, which keeps no such record.
    if [[ "${GITHUB_ACTIONS:-}" == 'true' ]]; then check_headers; fi
    strip "$binary"
    codesign --force -s - "$binary"
fi

"$root_dir/scripts/fetch-testdata.sh" "$testdata"
export VCPKG_ROOT="$vcpkg_root"
export VCPKG_INSTALLED_DIR="$root_dir/vcpkg_installed"
export VCPKG_EXE="$vcpkg_exe"
export TESSERACT_VERSION="$tesseract_version"
export BUILD_NUMBER="$build_number"
export OUTPUT_DIR="$output_dir"
"$root_dir/scripts/package.sh"

archive="$output_dir/tesseract-${tesseract_version}_${build_number}-${TARGET}.tar.gz"
TEST_IMAGES="$root_dir/test" \
TESTDATA="$testdata" \
"$root_dir/scripts/verify.sh" "$binary" "$archive"