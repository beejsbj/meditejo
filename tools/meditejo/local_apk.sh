# Sourced by the legacy root scripts only. Gradle can finish a release build
# without signing it, so always check the file handed to the next step.
LOCAL_RELEASE_APK=build/app/outputs/apk/prod/release/app-prod-release.apk
LOCAL_APKSIGNER=apksigner
if [[ -n "$MEDITEJO_BUILD_TOOLS" ]]; then
    LOCAL_APKSIGNER="$MEDITEJO_BUILD_TOOLS/apksigner"
    [[ "$LOCAL_APKSIGNER" = /* ]] || LOCAL_APKSIGNER="$PWD/$LOCAL_APKSIGNER"
fi

require_local_signing() {
    if [[ ! -f android/keystore.properties || ! -s android/keystore.properties ]]; then
        echo "Local prod releases require existing signing settings in android/keystore.properties." >&2
        echo "Use tools/meditejo/build_apk.sh instead (see docs/fork/BUILD.md). Never generate a replacement key." >&2
        return 1
    fi
    if ! command -v "$LOCAL_APKSIGNER" >/dev/null; then
        echo "APK verification requires apksigner on PATH or in MEDITEJO_BUILD_TOOLS." >&2
        return 1
    fi
}

verify_local_apk() {
    local apk=$1 certs digest signers
    if [[ ! -f "$apk" || ! -s "$apk" || -L "$apk" ]]; then
        echo "Missing or invalid release APK: $apk. Check the release signing settings." >&2
        return 1
    fi
    if ! certs=$("$LOCAL_APKSIGNER" verify --print-certs "$apk"); then
        echo "Refusing an unsigned or invalid release APK: $apk" >&2
        return 1
    fi

    # Match the single Meditejo signer required by tools/meditejo/release.sh.
    signers=$(grep -cE '^Signer #[0-9]+ certificate DN:' <<<"$certs" || true)
    digest=$(sed -n 's/^Signer #1 certificate SHA-256 digest: //p' <<<"$certs" | tr -d ':' | tr 'A-F' 'a-f')
    if [[ "$signers" != 1 || "$digest" != 0787ecf850d8df93f902db09a98dc61e9ce40fe139bf5435a535a62e185a5031 ]]; then
        echo "Expected exactly one pinned Meditejo signing certificate: $apk" >&2
        return 1
    fi
}

build_local_apk() {
    local dest=$1
    shift
    # A previous signed APK can survive even when Gradle now emits only
    # app-prod-release-unsigned.apk. Never consume a pre-existing output.
    if [[ -e "$LOCAL_RELEASE_APK" || -L "$LOCAL_RELEASE_APK" ]]; then
        echo "Stale APK at $LOCAL_RELEASE_APK. Run flutter clean before retrying." >&2
        return 1
    fi
    if [[ -L "$dest" || -d "$dest" ]]; then
        echo "Invalid APK destination: $dest" >&2
        return 1
    fi
    flutter build apk --flavor prod --release "$@"
    verify_local_apk "$LOCAL_RELEASE_APK"
    cp "$LOCAL_RELEASE_APK" "$dest"
    verify_local_apk "$dest"
}
