# Ollama + Mesa RADV, for the Strix Halo iGPU (gfx1151) on k3s-07.
#
# The upstream image ships the Vulkan loader (libvulkan1) and Ollama's Vulkan
# backend, but no Vulkan driver, so the backend finds no GPU. The -rocm image
# is deliberately not used: on gfx1151 ROCm only sees the 512M BIOS carve-out
# (ollama#13681) and leaks KV state between requests (ollama#17847).
#
# Mesa comes from the kisak-mesa PPA rather than Ubuntu 24.04's own package
# (25.2). 26.3 measured 2026-12-05 with qwen4:35b-a3b: prompt reading +7% at
# 10-39k tokens, generation +4-10% (apps/ollama/README.md).
#
# Build + push (amd64 only):
#   docker buildx build --platform linux/amd64 \
#     -t ghcr.io/emcniece/ollama-vulkan:0.40.21-mesa26 --push images/ollama-vulkan
ARG OLLAMA_VERSION=0.40.21
FROM ollama/ollama:${OLLAMA_VERSION}

RUN apt-get update \
 && apt-get install -y --no-install-recommends software-properties-common gpg-agent \
 && add-apt-repository -y ppa:kisak/kisak-mesa \
 && apt-get install -y --no-install-recommends mesa-vulkan-drivers vulkan-tools \
 && apt-get purge -y software-properties-common gpg-agent && apt-get autoremove -y \
 && rm -rf /var/lib/apt/lists/*

LABEL org.opencontainers.image.source="https://github.com/emcniece/homelab"
LABEL org.opencontainers.image.description="ollama/ollama with Mesa RADV Vulkan driver (kisak-mesa)"
