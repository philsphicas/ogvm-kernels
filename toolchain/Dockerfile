# Toolchain for reproducible ogvm kernel builds. The base image is pinned by
# digest and every installed package comes from one dated Ubuntu archive
# snapshot, so rebuilding this image yields the same compiler and tools.
# Changing either pin changes the kernels it builds. The base is Docker's
# official ubuntu:24.04 image, pulled from its Amazon ECR Public copy rather
# than Docker Hub, whose token service rate-limits CI runners; the digest is
# the same on both.
ARG BASE=public.ecr.aws/docker/library/ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391

# The snapshot service is HTTPS-only and the base image has no CA bundle. This
# throwaway stage supplies one; apt still verifies the archive signatures.
# Every apt-get retries failed downloads, as the archives sometimes fail
# requests from CI runners; retrying changes nothing that is installed.
FROM $BASE AS ca
RUN apt-get -o Acquire::Retries=5 update && \
    DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y --no-install-recommends ca-certificates

FROM $BASE
ARG SNAPSHOT=20261201T000000Z
COPY --from=ca /etc/ssl/certs/ca-certificates.crt /tmp/bootstrap-ca.crt
RUN apt-get -o Acquire::Retries=5 -o Acquire::https::CAInfo=/tmp/bootstrap-ca.crt update --snapshot "$SNAPSHOT" && \
    DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 -o Acquire::https::CAInfo=/tmp/bootstrap-ca.crt \
        install --snapshot "$SNAPSHOT" -y --no-install-recommends \
        bc bison cpio flex gcc-13-arm-linux-gnueabihf gcc-13-plugin-dev-arm-linux-gnueabihf \
        gcc-arm-linux-gnueabihf g++ gcc libc6-dev libc6-dev-armhf-cross libelf-dev libgmp-dev libmpc-dev libssl-dev \
        make patch perl python3 xz-utils && \
    rm -rf /var/lib/apt/lists/* /tmp/bootstrap-ca.crt && \
    dpkg-query -W -f '${Package} ${Version}\n' >/etc/ogvm-kernels-toolchain.txt
