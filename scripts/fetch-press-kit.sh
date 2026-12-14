#!/bin/sh
# SPDX-License-Identifier: MIT
set -eu

download_dir=$1
mkdir "$download_dir"

# File IDs come from the official VRChat Press Kit linked at https://hello.vrchat.com/press.
fetch() {
    name=$1
    id=$2
    sha256=$3
    file="$download_dir/$name"
    printf 'Downloading from the VRChat Press Kit: %s\n' "$name" >&2
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 --max-time 60 --retry 2 --output "$file" \
        "https://drive.usercontent.google.com/download?id=$id&export=download&confirm=t"
    sum=$(shasum -a 256 < "$file")
    if [ "${sum%% *}" != "$sha256" ]; then
        printf 'Press Kit checksum mismatch for %s.\n' "$name" >&2
        exit 1
    fi
}

fetch 'VRChat Logo Black.svg' '1cFZ5AFkMBX_vwPk4MXPXNtOU1XDaS9Hm' \
    '126180f3db75a8c53cfff6f29cca9a003d976b67d166f2bfe4b9acac9eb1a198'
fetch 'Landscape_CoverArt_Blue.png' '1fIF59RY6h_G-yzBrs3Cj-1YeAzMOmMbb' \
    'cc4f85c58b1cae2cbf8f128dcb8e59751cdc227d04e20736c51e1f7c4e82e61b'
fetch 'VRC_Campfire_1440.png' '14fEtqFJOg5A9St62lnvLSdJHHfs_cqtQ' \
    '4a6a262fc40ba71531f80d441b77f9ef78e467b91083ed5f0a6f4e99f0eb487a'
fetch 'VRC_Treehouse_5_1440.png' '1DN78zdSY9C6UZzlZHOPeeZAwJTqnReqM' \
    'af579fdc96777afcdc431e0843b0ff21f83c1338696d520d225c88a93729b07e'
