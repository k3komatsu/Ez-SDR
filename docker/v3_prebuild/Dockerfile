ARG UHD_VERSION=v4.7
FROM ghcr.io/k3komatsu/uhd:${UHD_VERSION} AS builder
# LDC 1.40以前はlibxml2.so.2を要求し、Ubuntu 26.04(UHD v4.10以降)では起動できない
ARG LDC_VERSION=1.39.0

WORKDIR /work

# clangが選ぶGCCと、入っているlibstdc++ヘッダのバージョンがずれている環境があるため揃える
# (Ubuntu 26.04のclang 21はGCC 16を選ぶが、libstdc++-16-devは未導入。24.04では何もしない)
RUN <<'EOF'
    set -e
    gccdir=$(clang++ -v -E -x c++ /dev/null -o /dev/null 2>&1 | sed -n 's|.*Selected GCC installation: .*/||p')
    if [ -n "$gccdir" ] && [ ! -d "/usr/include/c++/$gccdir" ]; then
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "libstdc++-$gccdir-dev"
        rm -rf /var/lib/apt/lists/*
    fi
EOF

# install bladeRF
RUN <<EOF
    set -e
    cd ~
    mkdir -p tmp
    cd tmp
    git clone -b 2023.02 https://github.com/Nuand/bladeRF.git ./bladeRF
    cd bladeRF/host
    mkdir build
    cd build
    # CMake 4はcmake_minimum_required<3.5を拒否し、GCC 15は-Werrorで落ちる(Ubuntu 26.04)
    cmake -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DTREAT_WARNINGS_AS_ERRORS=OFF -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local -DINSTALL_UDEV_RULES=ON -DBLADERF_GROUP=root ../
    make
    make install
    ldconfig
    cd /opt
    # mkdir bladeRF
    # cd bladeRF
    # wget https://www.nuand.com/fx3/bladeRF_fw_v2.4.0.img
    # wget https://www.nuand.com/fpga/v0.15.3/hostedxA4.rbf
    # wget https://www.nuand.com/fpga/v0.15.3/hostedxA5.rbf
    # wget https://www.nuand.com/fpga/v0.15.3/hostedxA9.rbf
    # wget https://www.nuand.com/fpga/v0.15.3/hostedx40.rbf
    # wget https://www.nuand.com/fpga/v0.15.3/hostedx115.rbf
EOF

# install HackRF (One / Pro)
RUN <<EOF
    set -e
    cd ~
    mkdir -p tmp
    cd tmp
    wget https://github.com/greatscottgadgets/hackrf/releases/download/v2026.01.3/hackrf-2026.01.3.tar.xz
    tar -xf hackrf-2026.01.3.tar.xz
    cd hackrf-2026.01.3/host
    mkdir build
    cd build
    cmake -DCMAKE_POLICY_VERSION_MINIMUM=3.5 ..
    make
    make install
    ldconfig
EOF

# install ldc
RUN <<EOF
    set -e
    cd /
    mkdir -p /dlang && wget https://dlang.org/install.sh -O /dlang/install.sh
    chmod +x /dlang/install.sh
    /dlang/install.sh install -p /dlang ldc-${LDC_VERSION}
    echo 'source /dlang/ldc-${LDC_VERSION}/activate' >> /root/.bashrc
EOF

# copy all files from the current directory to the container /work directory
COPY . .

RUN <<EOF
    set -e
    export LD_LIBRARY_PATH=$LD_LIBRARY_PATH:/usr/local/lib
    source /dlang/ldc-${LDC_VERSION}/activate
    cd /work
    dub test
    dub build --build=release
    cp /work/ezsdr /usr/bin
EOF

RUN <<'EOF'
    set -e
    mkdir -p /bundle
    cp -r --parents /usr/bin/ezsdr /bundle
    # ezsdrが必要とする共有ライブラリを再帰的に集める。
    # UHDのバージョンによってUbuntu・Boost・Pythonのバージョンが変わり、
    # ライブラリ名も変わる(例: 26.04ではlibboost_systemが消えlibpythonは3.14)ため直書きしない。
    # 見つからないライブラリがあれば止める(busyboxの土台には代わりが無く、起動して初めて落ちるため)
    if ldd /usr/bin/ezsdr | grep 'not found'; then exit 1; fi
    ldd /usr/bin/ezsdr | awk '$2 == "=>" && $3 ~ /^\// { print $3 }' | sort -u | while read -r lib; do
        cp -L -r --parents "$lib" /bundle
    done
    # ELFだけstripして小さくする(ELFでないファイルには触れない)
    find /bundle -type f \( -name '*.so*' -o -path '*/usr/bin/ezsdr' \) | while read -r f; do
        if [ "$(head -c4 "$f" | tail -c3)" = "ELF" ]; then
            strip --strip-unneeded "$f"
        fi
    done
    # ezsdrのPT_INTERPが指すローダの実体(/lib64のものはシンボリックリンク)
    cp -L /lib64/ld-linux-x86-64.so.2 /ld.so
EOF

RUN cp /work/client/ezsdr.py /work/client/sigdatafmt.py /bundle

# ランタイム段はbusyboxにして小さくする(bashとaptは無い)。
# libcを含む共有ライブラリは/bundleに入っているので、UHDイメージとUbuntuのバージョンを揃える必要は無い。
# glibcのローダはbusyboxに無いので、ezsdrのPT_INTERPが指す場所に置く
FROM busybox:1.37-musl
COPY --from=builder /bundle /bundle
COPY --from=builder /ld.so /lib64/ld-linux-x86-64.so.2
COPY docker/v3_prebuild/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
# COPY --from=0 /opt/bladeRF /opt/bladeRF
ENV LD_LIBRARY_PATH=/bundle/lib/x86_64-linux-gnu:/bundle/usr/lib/x86_64-linux-gnu:/bundle/usr/local/lib
WORKDIR /work
ENTRYPOINT ["/entrypoint.sh"]
