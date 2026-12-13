#!/usr/bin/env bash
# Build ductn-m2 — wrapper `m2` cho `ductn php:m2`.
#
# Script này cố tình gọn hơn build.sh của repo management/php-*:
# wrapper không cần PHP, Microsoft ODBC hay add-apt-repository. Chỉ cần
# debhelper để đóng gói một file shell duy nhất.
set -euo pipefail

error() { echo "::error::$*"; }
start_group() { echo "::group::$*"; }
end_group() { echo "::endgroup::"; }

# Chạy lệnh với quyền root khi cần. Trong Docker (ubuntu:*) process đã là root
# nên bỏ sudo; trên runner GitHub thì user là "runner" nên cần sudo.
# Đây là pattern dùng chung của các repo diepxuan/*.
run_as_sudo() {
    local _sudo=sudo
    command -v sudo >/dev/null 2>&1 || _sudo=''
    echo "Running as sudo: $*"
    if [[ $EUID -ne 0 ]]; then
        $_sudo "$@"
    else
        "$@"
    fi
}

source_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
debian_dir="$source_dir/debian"
changelog="$debian_dir/changelog"
# Workflow PPA đọc artefact tại src/diepxuan/<pkg>/dists/, nên ghi ra
# repo root chứ không phải src/. Xem debian-package-ppa.yml:
#   ls src/diepxuan/${matrix.packagename}/dists/ | grep .deb
dists_dir="$(cd "$source_dir/.." && pwd)/dists"

# ── Xác định distro/codename ────────────────────────────────────────────────
[[ -f /etc/os-release ]] && . /etc/os-release
[[ -f /etc/lsb-release ]] && . /etc/lsb-release

CODENAME=${CODENAME:-${DISTRIB_CODENAME:-}}
CODENAME=${CODENAME:-${VERSION_CODENAME:-}}
CODENAME=${CODENAME:-${UBUNTU_CODENAME:-}}

DISTRIB=${DISTRIB:-${DISTRIB_ID:-}}
DISTRIB=${DISTRIB:-${ID:-}}

RELEASE=${RELEASE:-${DISTRIB_RELEASE:-}}
RELEASE=${RELEASE:-${VERSION_ID:-}}

CODENAME=$(echo "$CODENAME" | tr '[:upper:]' '[:lower:]')
DISTRIB=$(echo "$DISTRIB" | tr '[:upper:]' '[:lower:]')
RELEASE=$(echo "$RELEASE" | cut -d. -f1-2 | tr '[:upper:]' '[:lower:]')

if [[ -z "$CODENAME" || -z "$DISTRIB" || -z "$RELEASE" ]]; then
    error "Unable to determine distro/codename (DISTRIB=$DISTRIB RELEASE=$RELEASE CODENAME=$CODENAME)"
    exit 1
fi

# ── Map runner codename ve codename PPA ho tro ─────────────────────────────
# GITHUB runner ubuntu-latest hien la Ubuntu 26.04 "resolute", nhung PPA chi
# phuc vu toi plucky (25.04). Neu giu nguyen, .deb se ten +ubuntu~26.04 va
# khong codename nao trong conf/distributions nhan -> mat trang.
# Chi nhung codename PPA co moi duoc build.
case "$CODENAME" in
    buster|bullseye|bookworm|trixie|bionic|focal|jammy|noble|oracular|plucky)
        ;;
    resolute)
        echo "::warning::Runner is $CODENAME (Ubuntu $RELEASE) which the PPA does not serve yet; publishing as plucky."
        CODENAME=plucky
        PPA_RELEASE=25.04
        ;;
    *)
        echo "::error::Unsupported codename '$CODENAME' (DISTRIB=$DISTRIB RELEASE=$RELEASE)."
        echo "::error::Supported: buster bullseye bookworm trixie bionic focal jammy noble oracular plucky."
        exit 1
        ;;
esac

echo "DISTRIB=$DISTRIB RELEASE=$RELEASE CODENAME=$CODENAME"

# ── Distro đã EOL: chuyển sang old-releases ────────────────────────────────
# oracular (24.10) đã hết vòng đời, archive.ubuntu.com không còn Release nên
# apt-get update fail:
#   E: The repository 'http://archive.ubuntu.com/ubuntu oracular Release'
#      does not have a Release file.
# Cùng cách xử lý như src/diepxuan/management/src/build.sh: thử archive trước,
# không 200 thì đổi sang old-releases.ubuntu.com.
maybe_switch_old_releases() {
    local code
    # Chỉ áp dụng cho Ubuntu. Debian có old-releases riêng (archive.debian.org)
    # và cấu hình khác, không xử lý ở đây.
    if [[ "$DISTRIB" != "ubuntu" ]]; then
        return 0
    fi
    # Chỉ chuyển khi probe CHẮC CHẮN thấy distro đã biến mất (404/410).
    # Không có curl, hoặc probe lỗi mạng -> giữ nguyên, vì đổi sai sang
    # old-releases sẽ làm hỏng cả distro còn sống (đã từng xảy ra: noble bị
    # đẩy sang old-releases và mất toàn bộ 7 distro).
    # ubuntu:* container không có curl; dùng bash /dev/tcp làm probe.
    if command -v curl >/dev/null 2>&1; then
        code=$(curl -fs -o /dev/null -w '%{http_code}' \
            "http://archive.ubuntu.com/ubuntu/dists/$CODENAME/Release" 2>/dev/null || true)
    else
        local path="/ubuntu/dists/$CODENAME/Release" status=""
        status=$( (exec 3<>"/dev/tcp/archive.ubuntu.com/80" &&
            printf 'HEAD %s HTTP/1.0\r\nHost: archive.ubuntu.com\r\n\r\n' "$path" >&3 &&
            head -n1 <&3) 2>/dev/null | grep -oE '[0-9]{3}' | head -n1 )
        # Không lấy được status (mạng lỗi, DNS hỏng) -> giữ nguyên, KHÔNG đổi.
        code="$status"
    fi
    case "$code" in
        404|410) ;;
        *) return 0 ;;
    esac
    echo "::warning::archive.ubuntu.com has no Release for $CODENAME (HTTP ${code:-?}); switching to old-releases.ubuntu.com"
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
        [[ -f "$f" ]] || continue
        run_as_sudo sed -i \
            -e 's|http://archive.ubuntu.com/ubuntu|http://old-releases.ubuntu.com/ubuntu|g' \
            -e 's|http://security.ubuntu.com/ubuntu|http://old-releases.ubuntu.com/ubuntu|g' \
            "$f" || true
    done
    if ls /etc/apt/sources.list.d/*.sources >/dev/null 2>&1; then
        for f in /etc/apt/sources.list.d/*.sources; do
            run_as_sudo sed -i \
                -e 's|http://archive.ubuntu.com/ubuntu|http://old-releases.ubuntu.com/ubuntu|g' \
                -e 's|http://security.ubuntu.com/ubuntu|http://old-releases.ubuntu.com/ubuntu|g' \
                "$f" || true
        done
    fi
}

start_group "Install build dependencies"
export DEBIAN_FRONTEND=noninteractive
maybe_switch_old_releases
run_as_sudo apt-get update -qq || true
run_as_sudo apt-get install -y --no-install-recommends \
    build-essential debhelper fakeroot dpkg-dev devscripts gnupg
end_group

# ── Ghim version theo codename ─────────────────────────────────────────────
# ĐÂY LÀ ĐIỂM SỬA QUAN TRỌNG.
#
# Trước đây wrapper nằm trong repo management và giữ version cố định
# `1.0.0+ppa~1`. reprepro coi (package, version, codename) là khoá, nên khi
# version không đổi nó bỏ qua:
#   "Skipping inclusion of 'ductn-m2' '1.0.0+ppa~1' ... as it has already ..."
# Kết quả: package chỉ vào được codename nào build lần đầu sau 2026-07-03,
# còn lại (buster, bionic, jammy, noble, oracular, plucky) không bao giờ có.
#
# Nay version mang distro/codename giống mọi package khác trong PPA:
#   ductn-m2 1.0.0+debian~12 / 1.0.0+ubuntu~24.04 ...
# nên mỗi codename có bản riêng và reprepro không bỏ qua nữa.
start_group "Update changelog version"
# dch/doc-* resolve debian/changelog theo cwd, nên phải đứng trong source tree.
cd "$source_dir"
base_version=$(head -n 1 "$changelog" | awk '{print $2}' | tr -d '()')
base_version=${base_version%%+*}
PPA_RELEASE=${PPA_RELEASE:-$RELEASE}
package_version="${base_version}+${DISTRIB}~${PPA_RELEASE}"

echo "base_version=$base_version package_version=$package_version"

current_version=$(dpkg-parsechangelog -l "$changelog" -S Version 2>/dev/null || echo "")
if [[ "$package_version" == "$current_version" ]]; then
    echo "Changelog already at $package_version; skipping."
else
    dch --package "ductn-m2" \
        --newversion "$package_version" \
        --distribution "$CODENAME" \
        --force-bad-version \
        -- "Build for $DISTRIB $RELEASE ($CODENAME)."
fi

head -n 5 "$changelog"
end_group

# ── Build ─────────────────────────────────────────────────────────────────
start_group "GPG/SSH configuration"
if ! gpg --list-keys --with-colons 2>/dev/null | grep -q 'fpr'; then
    echo "$GPG_KEY====" | tr -d '\n' | fold -w 4 | sed '$ d' | tr -d '\n' | fold -w 76 | base64 -di |
        gpg --batch --import || error "GPG import failed"
fi

# Key ký PPA đã hết hạn (expired 2025-03-12). dpkg-buildpackage --force-sign sẽ
# chết với "key is not signature-capable", chặn toàn bộ build. Gia hạn về vô
# hạn cho bản build trong CI — đây là pattern của diepxuan/diepxuan-archive-keyring.
KEYS=$(gpg --list-secret-keys --keyid-format=long 2>/dev/null | awk '/sec/{print $2}' | cut -d'/' -f2)
for KEY in $KEYS; do
    for script in "key 1\nexpire\n0\nsave" "expire\n0\nsave" "trust\n5\nsave"; do
        printf '%b\n' "$script" | gpg --batch --command-fd 0 --edit-key "$KEY" >/dev/null 2>&1 || true
    done
done

gpg --list-secret-keys --keyid-format=long || true
if gpg --list-secret-keys --with-colons 2>/dev/null | grep -q '^sec'; then
    DEB_SIGN_KEYID=$(gpg --list-keys --with-colons --fingerprint 2>/dev/null | awk -F: '/^fpr:/{print $10; exit}')
    export DEB_SIGN_KEYID
fi
end_group

start_group "Build binary and source package"
cd "$source_dir"
# --force-sign cần key đã gia hạn ở bước GPG phía trên. Nếu vẫn không có key
# thì build không ký để vẫn ra .deb (reprepro includedeb không bắt buộc chữ ký).
if gpg --list-secret-keys --with-colons 2>/dev/null | grep -q '^sec'; then
    dpkg-buildpackage --force-sign || dpkg-buildpackage --force-sign -d
    dpkg-buildpackage --force-sign -S || dpkg-buildpackage --force-sign -S -d
else
    echo "No GPG secret key; building unsigned."
    dpkg-buildpackage -us -uc || dpkg-buildpackage -us -uc -d
fi
end_group

start_group "Move build artifacts"
mkdir -p "$dists_dir"
regex='.*(\.deb|\.ddeb|\.buildinfo|\.changes|\.dsc|\.tar\.xz|\.tar\.gz|\.tar\.[[:alpha:]]+)$'
for dir in "$source_dir" "$(dirname "$source_dir")"; do
    while read -r file; do
        mv -vf "$dir/$file" "$dists_dir/"
    done < <(ls "$dir" | grep -E "$regex" || true)
done
ls -la "$dists_dir"
end_group

# Không dput. Kênh publish là reprepro trong diepxuan/.github.
start_group "Done"
echo "Artifacts in $dists_dir. Publishing is handled by diepxuan/.github (reprepro)."
end_group
