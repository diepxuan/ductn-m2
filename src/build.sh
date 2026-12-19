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

# ── Distro đã EOL: chuyển sang kho lưu trữ ─────────────────────────────────
# Ubuntu dùng old-releases.ubuntu.com, Debian dùng archive.debian.org. Hai kho
# này khác đường dẫn nên tách nhánh, nhưng cùng nguyên tắc: chỉ đổi khi probe
# CHẮC CHẮN thấy distro đã biến mất.
#
# Vì sao cần cho Debian: bullseye vẫn trả 200 cho Release trên deb.debian.org
# nhưng file .deb cụ thể thì 404, làm apt-get install chết:
#   E: Failed to fetch .../gnupg_2.2.27-2+deb11u3_all.deb  404  Not Found
# File đó chỉ còn trên archive.debian.org.
#
# archive.debian.org không có trường Valid-Until nên apt không từ chối vì hết
# hạn. Đã kiểm chứng ngày 2026-12-14:
#   archive/debian/dists/bullseye/Release                 -> 200, không Valid-Until
#   archive/debian-security/dists/bullseye-security/Release -> 200
#   .../gnupg_2.2.27-2+deb11u3_all.deb                   -> 200 (deb.d.o: 404)
#
# Lưu ý: Debian KHÔNG có codename "bullseye/updates" trên archive; tên đúng là
# "bullseye-security". Nếu sources.list còn dòng cũ dạng security.debian.org,
# ta đổi cả host lẫn đường dẫn.
# Đổi sources.list của Debian sang archive.debian.org khi distro đã EOL.
#
# KHÔNG probe `dists/<codename>/Release`: với bullseye nó vẫn 200 trên
# deb.debian.org, chỉ các file .deb cụ thể mới 404 (đo 2026-12-14). Cũng
# KHÔNG hardcode tên file .deb: không có file mẫu nào đúng cho mọi codename,
# hardcode sẽ khiến bookworm/trixie bị đổi nhầm.
#
# Cách đúng: chạy thử `apt-get update` rồi xem apt có báo lỗi thiếu file
# không. Đó chính là điều kiện thật làm bước cài dependency chết:
#   E: Failed to fetch .../gnupg_2.2.27-2+deb11u3_all.deb  404  Not Found
#   E: Unable to fetch some archives
switch_debian_archive() {
    local out

    # Chỉ xét Debian đã quá cũ. bookworm/trixie còn sống.
    case "$CODENAME" in
        buster|bullseye) ;;
        *) return 0 ;;
    esac

    # Vì sao không probe `dists/<codename>/Release`: bullseye vẫn trả 200 cho
    # Release trên deb.debian.org (đo 2026-12-14), chỉ file .deb cụ thể mới
    # 404. Probe Release sẽ bỏ sót đúng trường hợp cần sửa.
    #
    # Vì sao không probe một file .deb mẫu: không có tên file nào đúng cho mọi
    # codename, và dùng mẫu của bullseye cho bookworm/trixie sẽ khiến chúng bị
    # đổi nhầm sang archive (đã thử và sai).
    #
    # Cách dùng: chạy apt-get update thật, đọc lỗi của chính nó. Đây là điều
    # kiện thật làm bước cài dependency chết.
    #
    # buster và bullseye đều đã qua EOL nên mặc định chuyển; chỉ giữ lại nếu
    # archive cũng không có (hiếm).
    out=$(run_as_sudo apt-get update 2>&1 || true)

    if grep -qiE 'Failed to fetch .*404|does not have a Release file|is not valid yet|no longer has a Release|Unable to fetch some archives' <<<"$out"; then
        echo "::warning::apt reported missing files for $CODENAME; switching to archive.debian.org"
    else
        echo "::warning::$CODENAME is past EOL; switching to archive.debian.org preemptively"
    fi

    # Tên suite security KHÁC NHAU giữa các codename trên archive:
    #   buster   -> buster/updates      (buster-security KHÔNG tồn tại: HTTP 404)
    #   bullseye -> bullseye-security   (bullseye/updates KHÔNG tồn tại: HTTP 404)
    # Đã đo 2026-12-18:
    #   http://archive.debian.org/debian-security/dists/buster/updates/Release   -> 200
    #   http://archive.debian.org/debian-security/dists/buster-security/Release  -> 404
    #   http://archive.debian.org/debian-security/dists/bullseye/updates/Release -> 404
    #   http://archive.debian.org/debian-security/dists/bullseye-security/Release -> 200
    #
    # Trước đây script luôn đổi sang "$CODENAME-security", nên buster thành
    # buster-security -> 404 -> đoạn dưới xoá luôn dòng security, mất bản
    # libc6-dev trong buster/updates (2.28-10+deb10u4) mà buster main (deb10u1)
    # không có. Kết quả: apt báo
    #   build-essential : Depends: libc6-dev but it is not going to be installed
    #   E: Unable to correct problems, you have held broken packages.
    # Đã tái lập bằng podman debian:10; giữ đúng suite thì cài được.
    case "$CODENAME" in
        buster) SENDSEC_SUITE="$CODENAME/updates" ;;
        *)      SENDSEC_SUITE="$CODENAME-security" ;;
    esac

    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
        [[ -f "$f" ]] || continue
        run_as_sudo sed -i \
            -e 's|https\?://deb\.debian\.org/debian|http://archive.debian.org/debian|g' \
            -e 's|https\?://security\.debian\.org/debian-security|http://archive.debian.org/debian-security|g' \
            -e 's|https\?://security\.debian\.org/|http://archive.debian.org/debian-security/|g' \
            -e "s|/dists/$CODENAME/updates|/dists/$SENDSEC_SUITE|g" \
            -e "s|/dists/$CODENAME-security|/dists/$SENDSEC_SUITE|g" \
            -e "s| $CODENAME/updates| $SENDSEC_SUITE|g" \
            -e "s| $CODENAME-security| $SENDSEC_SUITE|g" \
            "$f" || true
    done

    if ls /etc/apt/sources.list.d/*.sources >/dev/null 2>&1; then
        for f in /etc/apt/sources.list.d/*.sources; do
            run_as_sudo sed -i \
                -e 's|https\?://deb\.debian\.org/debian|http://archive.debian.org/debian|g' \
                -e 's|https\?://security\.debian\.org/debian-security|http://archive.debian.org/debian-security|g' \
                -e "s|/dists/$CODENAME/updates|/dists/$SENDSEC_SUITE|g" \
                -e "s|/dists/$CODENAME-security|/dists/$SENDSEC_SUITE|g" \
                -e "s| $CODENAME/updates| $SENDSEC_SUITE|g" \
                -e "s| $CODENAME-security| $SENDSEC_SUITE|g" \
                "$f" || true
        done
    fi

    # Một số codename không có thư mục security trên archive (buster-security
    # trả 404). Giữ dòng đó lại sẽ làm apt-get update fail và kéo theo toàn bộ
    # bước cài dependency. Vô hiệu hoá nếu Release của nó không tồn tại.
    local securl="http://archive.debian.org/debian-security/dists/$SENDSEC_SUITE/Release"
    local seccode
    if command -v curl >/dev/null 2>&1; then
        seccode=$(curl -fs -o /dev/null -w '%{http_code}' "$securl" 2>/dev/null || true)
    else
        seccode=$( (exec 3<>"/dev/tcp/archive.debian.org/80" &&
            printf 'HEAD /debian-security/dists/%s/Release HTTP/1.0\r\nHost: archive.debian.org\r\n\r\n' "$SENDSEC_SUITE" >&3 &&
            head -n1 <&3) 2>/dev/null | grep -oE '[0-9]{3}' | head -n1 )
    fi
    if [[ "$seccode" != "200" ]]; then
        echo "::warning::archive.debian.org has no $SENDSEC_SUITE (HTTP ${seccode:-?}); commenting those lines out"
        for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
            [[ -f "$f" ]] || continue
            run_as_sudo sed -i \
                -e "/archive\\.debian\\.org\\/debian-security/d" \
                "$f" || true
        done
    fi

    echo "--- sources sau khi đổi ---"
    grep -rhE '^(deb|URIs)' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | head -20 || true
}

maybe_switch_old_releases() {
    local code

    if [[ "$DISTRIB" == "debian" ]]; then
        switch_debian_archive
        return 0
    fi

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

# archive.debian.org ký index bằng key cũ của Debian (buster: 648ACFD622F3D138,
# 0E98404D386FA1D9; bullseye: ...). Container debian:10/11 KHÔNG có các key đó
# trong /usr/share/keyrings, nên apt báo:
#   W: GPG error: ... NO_PUBKEY 648ACFD622F3D138
# rồi bước install thất bại với thông báo khó hiểu:
#   build-essential : Depends: libc6-dev but it is not going to be installed
#   E: Unable to correct problems, you have held broken packages.
#
# apt-get update -qq nuốt mất phần W: nên nguyên nhân thật bị che.
#
# Với codename EOL ta KHÔNG cố lấy key mới (không còn trên keyserver tin cậy);
# thay vào đó cho phép index không xác thực CHỈ trong container build dùng-một-
# lần này. Đây không phải máy người dùng: .deb vẫn được ký lại bằng GPG của
# DiepXuan trước khi vào PPA, và reprepro verify chữ ký đó.
UNTRUSTED_ARCHIVE=false
case "$CODENAME" in
    buster|bullseye) UNTRUSTED_ARCHIVE=true ;;
esac

APT_EXTRA_OPTS=()
if [[ "$UNTRUSTED_ARCHIVE" == "true" ]]; then
    echo "::warning::$CODENAME is EOL; apt index from archive.debian.org is old-signed, allowing unauthenticated fetch inside this throwaway build container only"
    # Cần CẢ BA: Check-Valid-Until (index cũ), AllowInsecureRepositories (cho
    # update chấp nhận repo không ký) và AllowUnauthenticated (cho install
    # dùng .deb từ repo đó). Thiếu AllowInsecureRepositories thì apt-get update
    # vẫn fail "is not signed" và danh sách package rỗng — đã kiểm chứng:
    #   thiếu  -> E: The repository ... is not signed / 0 package
    #   đủ     -> 133 package resolve, cài build-essential được
    APT_EXTRA_OPTS=(
        -o Acquire::Check-Valid-Until=false
        -o Acquire::AllowInsecureRepositories=true
        -o APT::Get::AllowUnauthenticated=true
    )
fi

run_as_sudo apt-get update -qq "${APT_EXTRA_OPTS[@]}" || true
run_as_sudo apt-get install -y --no-install-recommends "${APT_EXTRA_OPTS[@]}" \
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
    # `expire 0 / save` KHÔNG phải no-op: nó ký lại binding (uid self-sig 0x13 +
    # subkey binding 0x18) theo thời gian HIỆN TẠI. APT Debian 13 dùng sqv
    # (Sequoia), đòi binding phải có hiệu lực TẠI thời điểm chữ ký InRelease:
    #   Signing key on C8BD5D6C... is not bound:
    #     No binding signature at time 2026-12-14T03:19:15Z
    # Vì vậy ký lại tại mốc CỐ ĐỊNH = max(uid binding, created+1) để key giữ
    # nguyên binding qua mọi lần build. Sớm hơn uid binding thì gpg từ chối;
    # bằng đúng thời điểm tạo key thì gpg báo `Time conflict`.
    target_ts=$(gpg --with-colons --list-secret-keys "$KEY" 2>/dev/null |
        awk -F: '
          $1 == "sec" || $1 == "ssb" { if ($6 + 1 > t) t = $6 + 1 }
          $1 == "uid" { if ($6 > t) t = $6 }
          END { print t }
        ')

    if [ -n "$target_ts" ]; then
        echo "Ký lại expire tại mốc ổn định: $target_ts"
        for script in "key 1\nexpire\n0\nsave" "expire\n0\nsave"; do
            printf '%b\n' "$script" |
                gpg --batch --faked-system-time "${target_ts}!" --command-fd 0 --edit-key "$KEY" >/dev/null 2>&1 || true
        done
    fi

    printf '%b\n' "trust\n5\nsave" |
        gpg --batch --command-fd 0 --edit-key "$KEY" >/dev/null 2>&1 || true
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
