#!/bin/bash
# Check the built packages before they are released, one check per call so a
# failing step names itself in the workflow:
#
#   audit.sh control       the control fields the OwnGoal source requires,
#                          identity/firmware floor from apelin-project.json,
#                          and maintainer script shebangs/placeholders
#   audit.sh ownership     every file in the package is root's and laid out
#                          under its bootstrap prefix
#   audit.sh slices        the dylib carries its package architecture's slices,
#                          bootstrap linkage/rpaths, and no foreign paths
#   audit.sh signature     the dylib is ad hoc signed
#   audit.sh entitlements  the dylib carries no entitlements
#   audit.sh filter        the filter plist names the executables of the project
set -eu

cd "$(dirname "$0")/../.."
project=apelin-project.json
check="${1:?usage: audit.sh control|ownership|slices|signature|entitlements|filter}"

product="$(jq -r --arg id "$(jq -r .package.tweakFilter.dylib "$project")" \
  '.products[] | select(.id == $id) | .name' "$project")"
bundles="$(jq -r '.package.tweakFilter.bundles // [] | .[]' "$project")"
executables="$(jq -r '.package.tweakFilter.executables // [] | .[]' "$project")"
expected_postinst="$(jq -r '.package.maintainerScripts.postinst // ""' "$project")"

shopt -s nullglob
debs=(build/*.deb)
if [ "${#debs[@]}" -ne 2 ]; then
  echo "expected two packages in build/, found ${#debs[@]}" >&2
  exit 1
fi

fail() { echo "$1" >&2; exit 1; }

dir=""
ctrl=""
cleanup() {
  if [ -n "${dir:-}" ] && [ -d "$dir" ]; then
    rm -rf -- "${dir:?}"
  fi
  if [ -n "${ctrl:-}" ] && [ -d "$ctrl" ]; then
    rm -rf -- "${ctrl:?}"
  fi
}
trap cleanup EXIT

# Extract one package without running any maintainer script; the caller removes it.
extract() {
  dir="$(mktemp -d "${TMPDIR:-/tmp}/devicehubenabler-audit.XXXXXX")"
  dpkg-deb -x "$1" "$dir"
}

extract_control() {
  ctrl="$(mktemp -d "${TMPDIR:-/tmp}/devicehubenabler-ctrl.XXXXXX")"
  dpkg-deb -e "$1" "$ctrl"
}

seen_arm64=0
seen_arm64e=0

for deb in "${debs[@]}"; do
  arch="$(dpkg-deb -f "$deb" Architecture)"
  case "$arch" in
    iphoneos-arm64e) expected="arm64e"; prefix=""; seen_arm64e=$((seen_arm64e + 1)) ;;
    iphoneos-arm64) expected="arm64 arm64e"; prefix="/var/jb"; seen_arm64=$((seen_arm64 + 1)) ;;
    *) fail "$deb: unexpected Architecture $arch" ;;
  esac

  case "$check" in
    control)
      echo "== $deb"
      for field in Package Name Version Architecture Description Maintainer Author Section Depends; do
        value="$(dpkg-deb -f "$deb" "$field")"
        [ -n "$value" ] || fail "$deb: control lacks $field"
        printf '%s: %s\n' "$field" "$value"
      done
      [ "$(dpkg-deb -f "$deb" Package)" = "$(jq -r .package.id "$project")" ] || fail "$deb: wrong Package"
      [ "$(dpkg-deb -f "$deb" Version)" = "$(jq -r .package.version "$project")" ] || fail "$deb: wrong Version"
      depends_value="$(dpkg-deb -f "$deb" Depends)"
      printf '%s\n' "$depends_value" | grep -Eq "(^|, )firmware \(>= $(jq -r .deploymentTarget "$project")\)(,|$)" \
        || fail "$deb: Depends lacks the firmware floor"

      extract_control "$deb"
      if [ -n "$expected_postinst" ] && [ ! -f "$ctrl/postinst" ]; then
        fail "$deb: missing expected postinst maintainer script"
      fi
      if [ -f "$ctrl/postinst" ]; then
        [ -x "$ctrl/postinst" ] || fail "$deb: postinst is not executable"
        shebang="$(head -n 1 "$ctrl/postinst")"
        expected_shebang="#!${prefix}/bin/sh"
        echo "postinst shebang: $shebang (expected $expected_shebang)"
        [ "$shebang" = "$expected_shebang" ] \
          || fail "$deb: postinst shebang '$shebang', expected '$expected_shebang'"
        if grep -Eq '@(PREFIX|ROOTFS)@' "$ctrl/postinst"; then
          fail "$deb: postinst contains an unsubstituted placeholder"
        fi
        sh -n "$ctrl/postinst" || fail "$deb: postinst failed sh -n syntax check"
        if [ "$arch" = "iphoneos-arm64e" ] && grep -Fq '/var/jb' "$ctrl/postinst"; then
          fail "$deb: roothide postinst must not reference /var/jb"
        fi
        if [ "$arch" = "iphoneos-arm64" ] && grep -Fq '/rootfs' "$ctrl/postinst"; then
          fail "$deb: rootless postinst must not reference /rootfs"
        fi
      fi
      rm -rf -- "${ctrl:?}"
      ctrl=""
      ;;
    ownership)
      echo "== $deb"
      contents="$(dpkg-deb -c "$deb")"
      [ -n "$contents" ] || fail "$deb: empty package payload"
      printf '%s\n' "$contents"
      # The installer does not chown for a package: every entry must be root's.
      if printf '%s\n' "$contents" | awk '{ print $2 }' | grep -qv '^root/root$'; then
        fail "$deb: a file is not owned by root/root"
      fi
      paths="$(printf '%s\n' "$contents" \
        | sed -E 's/^[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+//')"
      while IFS= read -r path; do
        [ -n "$path" ] || continue
        case "$arch" in
          iphoneos-arm64)
            case "$path" in
              ./|./var/|./var/jb/|./var/jb/*) ;;
              *) fail "$deb: rootless payload path '$path' is outside /var/jb" ;;
            esac
            ;;
          iphoneos-arm64e)
            case "$path" in
              ./var/jb|./var/jb/*)
                fail "$deb: roothide payload path '$path' must not live under /var/jb" ;;
            esac
            ;;
        esac
      done <<EOF
$paths
EOF
      expected_dylib=".${prefix}/Library/MobileSubstrate/DynamicLibraries/${product}.dylib"
      expected_plist=".${prefix}/Library/MobileSubstrate/DynamicLibraries/${product}.plist"
      printf '%s\n' "$paths" | grep -Fxq "$expected_dylib" \
        || fail "$deb: payload is missing $expected_dylib"
      printf '%s\n' "$paths" | grep -Fxq "$expected_plist" \
        || fail "$deb: payload is missing $expected_plist"
      ;;
    slices)
      extract "$deb"
      dylib="$dir$prefix/Library/MobileSubstrate/DynamicLibraries/$product.dylib"
      [ -x "$dylib" ] || fail "$deb: $prefix/Library/MobileSubstrate/DynamicLibraries/$product.dylib missing or not executable"
      got="$(lipo -archs "$dylib")"
      echo "$deb: $product.dylib slices: $got (expected $expected)"
      [ "$got" = "$expected" ] || fail "$deb: slices $got, expected $expected"

      for slice_arch in $expected; do
        raw_otool_L="$(otool -arch "$slice_arch" -L "$dylib")"
        linked="$(printf '%s\n' "$raw_otool_L" | awk '/^[[:space:]]/ { print $1 }')"
        raw_otool_l="$(otool -arch "$slice_arch" -l "$dylib")"
        rpaths="$(printf '%s\n' "$raw_otool_l" | awk '
          $1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next }
          in_rpath && $1 == "path" { print $2; in_rpath = 0 }
        ')"

        if printf '%s\n' "$linked" | grep -Eiq 'libvroot'; then
          fail "$deb ($slice_arch): dylib must not link libvrootapi"
        fi

        case "$arch" in
          iphoneos-arm64)
            if printf '%s\n' "$linked" | grep -Fq '@loader_path/.jbroot'; then
              fail "$deb ($slice_arch): rootless dylib must not reference @loader_path/.jbroot"
            fi
            if printf '%s\n' "$rpaths" | grep -Fq '@loader_path/.jbroot'; then
              fail "$deb ($slice_arch): rootless LC_RPATH must not reference @loader_path/.jbroot"
            fi
            if printf '%s\n' "$linked" | grep -Eiq 'libroothide'; then
              fail "$deb ($slice_arch): rootless dylib must not link libroothide"
            fi
            printf '%s\n' "$linked" | grep -Eq '^(@rpath|/var/jb/Library/Frameworks)/CydiaSubstrate\.framework/CydiaSubstrate$|^/var/jb/usr/lib/libsubstrate\.dylib$' \
              || fail "$deb ($slice_arch): rootless dylib does not link rootless substrate"
            printf '%s\n' "$rpaths" | grep -Fxq '/var/jb/Library/Frameworks' \
              || fail "$deb ($slice_arch): rootless dylib lacks LC_RPATH /var/jb/Library/Frameworks"
            printf '%s\n' "$rpaths" | grep -Fxq '/var/jb/usr/lib' \
              || fail "$deb ($slice_arch): rootless dylib lacks LC_RPATH /var/jb/usr/lib"
            ;;
          iphoneos-arm64e)
            printf '%s\n' "$linked" | grep -Fxq '@loader_path/.jbroot/usr/lib/libsubstrate.dylib' \
              || fail "$deb ($slice_arch): roothide dylib does not link @loader_path/.jbroot/usr/lib/libsubstrate.dylib"
            if printf '%s\n' "$linked" | grep -Fq '/var/jb'; then
              fail "$deb ($slice_arch): roothide dylib must not link /var/jb paths"
            fi
            if printf '%s\n' "$rpaths" | grep -Fq '/var/jb'; then
              fail "$deb ($slice_arch): roothide LC_RPATH must not reference /var/jb"
            fi
            ;;
        esac
      done

      case "$arch" in
        iphoneos-arm64)
          if LC_ALL=C grep -aF '@loader_path/.jbroot' "$dylib" >/dev/null; then
            fail "$deb: rootless dylib embeds @loader_path/.jbroot"
          fi
          if LC_ALL=C grep -aFi 'libroothide' "$dylib" >/dev/null; then
            fail "$deb: rootless dylib embeds libroothide"
          fi
          ;;
        iphoneos-arm64e)
          if LC_ALL=C grep -aF '/var/jb' "$dylib" >/dev/null; then
            fail "$deb: roothide dylib embeds /var/jb"
          fi
          ;;
      esac

      rm -rf -- "${dir:?}"
      dir=""
      ;;
    signature)
      extract "$deb"
      dylib="$dir$prefix/Library/MobileSubstrate/DynamicLibraries/$product.dylib"
      [ -x "$dylib" ] || fail "$deb: $prefix/Library/MobileSubstrate/DynamicLibraries/$product.dylib missing or not executable"
      codesign_info="$(codesign -dvv "$dylib" 2>&1 || true)"
      printf '%s\n' "$codesign_info"
      codesign -v "$dylib" 2>&1 || fail "$deb: $product.dylib signature does not verify"
      printf '%s\n' "$codesign_info" | grep -Eq 'Signature=adhoc|flags=0x[0-9a-f]*\((.*)?adhoc' \
        || fail "$deb: $product.dylib is not ad hoc signed"
      printf '%s\n' "$codesign_info" | grep -q '^TeamIdentifier=not set$' \
        || fail "$deb: $product.dylib carries a team identifier"
      rm -rf -- "${dir:?}"
      dir=""
      ;;
    entitlements)
      extract "$deb"
      dylib="$dir$prefix/Library/MobileSubstrate/DynamicLibraries/$product.dylib"
      [ -x "$dylib" ] || fail "$deb: $prefix/Library/MobileSubstrate/DynamicLibraries/$product.dylib missing or not executable"
      entitlements="$(codesign -d --entitlements - --xml "$dylib" 2>/dev/null || true)"
      echo "$deb: entitlements: ${entitlements:-<none>}"
      if printf '%s' "$entitlements" | grep -q '<key>'; then
        fail "$deb: $product.dylib carries entitlements"
      fi
      rm -rf -- "${dir:?}"
      dir=""
      ;;
    filter)
      extract "$deb"
      plist="$dir$prefix/Library/MobileSubstrate/DynamicLibraries/$product.plist"
      [ -f "$plist" ] || fail "$deb: $prefix/Library/MobileSubstrate/DynamicLibraries/$product.plist missing"
      cat "$plist"
      for bundle in $bundles; do
        grep -Fq "<string>$bundle</string>" "$plist" \
          || fail "$deb: the filter does not name bundle $bundle"
      done
      for executable in $executables; do
        grep -Fq "<string>$executable</string>" "$plist" \
          || fail "$deb: the filter does not name $executable"
      done
      rm -rf -- "${dir:?}"
      dir=""
      ;;
    *) fail "unknown check $check" ;;
  esac
done

[ "$seen_arm64" -eq 1 ] && [ "$seen_arm64e" -eq 1 ] \
  || fail "expected one iphoneos-arm64 and one iphoneos-arm64e package (got arm64=$seen_arm64, arm64e=$seen_arm64e)"
