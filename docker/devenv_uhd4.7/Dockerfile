FROM ghcr.io/k3komatsu/uhd:v4.7

# install bladeRF (libbladeRF 2.6.0 = タグ2025.10。docker/v3_prebuild/Dockerfileと同じ。ライブラリとbladeRF-cliだけを作る)
RUN <<EOF
    set -e
    cd ~
    mkdir -p tmp
    cd tmp
    git clone --depth 1 -b 2025.10 https://github.com/Nuand/bladeRF.git ./bladeRF
    cd bladeRF/host
    sed -i 's|^add_subdirectory(utilities)|add_subdirectory(utilities/bladeRF-cli)|' CMakeLists.txt
    grep -q '^add_subdirectory(utilities/bladeRF-cli)' CMakeLists.txt
    mkdir build
    cd build
    cmake -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local -DINSTALL_UDEV_RULES=ON -DBLADERF_GROUP=root ../
    make
    make install
    ldconfig
EOF

# install HackRF (One / Pro)
RUN <<EOF
    cd ~
    mkdir -p tmp
    cd tmp
    wget https://github.com/greatscottgadgets/hackrf/releases/download/v2026.01.3/hackrf-2026.01.3.tar.xz
    tar -xf hackrf-2026.01.3.tar.xz
    cd hackrf-2026.01.3/host
    mkdir build
    cd build
    cmake ..
    make
    make install
    ldconfig
EOF

# install ldc
RUN <<EOF                                    
    cd /
    mkdir -p /dlang && wget https://dlang.org/install.sh -O /dlang/install.sh
    chmod +x /dlang/install.sh
    /dlang/install.sh install -p /dlang ldc-1.39.0
    echo 'source /dlang/ldc-1.39.0/activate' >> /root/.bashrc
EOF
