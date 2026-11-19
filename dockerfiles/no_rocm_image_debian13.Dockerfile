# This Docker image is used for TheRock builds and tests, providing a clean ROCm-less container

FROM ghcr.io/loong64/debian:trixie

RUN apt update && apt install sudo -y

# Create tester user with sudo privileges and render/video permissions
RUN useradd -m -s /bin/bash -U -G sudo tester
RUN groupadd -g 109 render && usermod -a -G render,video tester
# New added for disable sudo password
RUN echo '%sudo ALL=(ALL) NOPASSWD:ALL' >> /etc/sudoers

# Set as default user
USER tester

RUN sudo apt-get update -y \
    && sudo apt-get install -y --no-install-recommends \
    curl \
    ca-certificates \
    git \
    jq \
    unzip \
    zip \
    cmake \
    ninja-build \
    clang \
    lld \
    wget \
    psmisc \
    libgfortran5

RUN curl -s https://packagecloud.io/install/repositories/github/git-lfs/script.deb.sh | sudo bash && \
    sudo apt-get install git-lfs

RUN curl -sSL https://github.com/loong64/uv/releases/latest/download/uv-loongarch64-unknown-linux-gnu.tar.gz | sudo tar xz --strip-components=1 -C /usr/local/bin

ENV UV_EXTRA_INDEX_URL=https://mirrors.loong64.com/pypi/simple

WORKDIR /home/tester/
