#!/usr/bin/env bash
# The steps of one Kubernetes patch release, for the jobs of
# .github/workflows/release-version.yaml:
#
#   release-version.sh build <version> <dir>
#       download.sh gets the amd64 and arm64 binaries (from dl.k8s.io, or built
#       from source when a Go dependency pin raises a dependency) and packs
#       the files of the GitHub release into <dir>/release-files.tar. A missing
#       file fails here, before anything is published. Then it builds the full
#       and the control plane image, for both architectures, into OCI archives
#       in <dir>, without pushing them.
#   release-version.sh publish <version> <dir>
#       Pushes the images from the OCI archives in <dir> as they were built,
#       then uploads the archives to the GitHub release. Images first: a
#       release that exists without its images would make the daily build
#       skip the version.
#
# Env for publish: REPO (owner/name of this repository) and GH_TOKEN, and a
# registry login for skopeo (docker login is enough).
set -euo pipefail

cmd="${1:?usage: $0 build|publish <version> <dir>}"
version="${2:?usage: $0 ${cmd} <kubernetes version, e.g. v1.36.7> <dir>}"
dir="${3:?usage: $0 ${cmd} <version> <dir>}"
mkdir -p "$dir"
dir="$(cd "$dir" && pwd)"
cd "$(dirname "$0")"

archives=(
  "kubernetes-${version}-amd64.tar.gz"
  "kubernetes-${version}-arm64.tar.gz"
  "kubernetes-${version}-amd64-full.tar.gz"
  "kubernetes-${version}-arm64-full.tar.gz"
)
# The binaries the images copy (Dockerfile), per architecture.
image_binaries=(kube-apiserver kube-controller-manager kube-scheduler helm etcd etcdctl etcdutl kine konnectivity-server)

# The image tags, each built into <dir>/<tag>.oci.tar: the full image (with
# the node archives) and the control plane image.
image_tags=("${version}-full" "${version}")

# files: everything the GitHub release needs, from a build.
files() {
  local arch bin
  printf '%s\n' "${archives[@]}" "kubernetes-${version}.txt"
  for arch in amd64 arm64; do
    for bin in "${image_binaries[@]}"; do
      echo "${bin}-${arch}"
    done
  done
}

# image <tag>: builds ghcr.io/loft-sh/kubernetes:<tag> for both architectures
# into <dir>/<tag>.oci.tar.
image() {
  docker buildx build --platform linux/amd64,linux/arm64 -t "ghcr.io/loft-sh/kubernetes:$1" \
    -o "type=oci,dest=${dir}/$1.oci.tar" .
}

case "$cmd" in
  build)
    for arch in amd64 arm64; do
      if ! ./download.sh --kubernetes-version "$version" --target-arch "$arch"; then
        echo "::error::Failed to get the ${arch} binaries of Kubernetes ${version}"
        exit 1
      fi
    done
    # tar fails on a missing file: download.sh does not stop on every failed
    # download, e.g. a konnectivity image that is not published.
    if ! files | tar -cf "${dir}/release-files.tar" -T -; then
      echo "::error::The build of Kubernetes ${version} is missing files; nothing of it is published"
      exit 1
    fi
    # The full image copies every kubernetes-*-<arch>.tar.gz here: the node
    # archives, not the -full ones.
    rm -f "kubernetes-${version}-amd64-full.tar.gz" "kubernetes-${version}-arm64-full.tar.gz"
    image "${image_tags[0]}"
    # The control plane image has no node archives.
    rm -f "kubernetes-${version}-amd64.tar.gz" "kubernetes-${version}-arm64.tar.gz"
    image "${image_tags[1]}"
    ;;
  publish)
    repo="${REPO:?REPO is required}"
    for tag in "${image_tags[@]}"; do
      # --all: the image index with both architectures and the attestations.
      skopeo copy --all "oci-archive:${dir}/${tag}.oci.tar" "docker://ghcr.io/loft-sh/kubernetes:${tag}"
    done
    tar -xf "${dir}/release-files.tar"
    if gh release view "$version" --repo "$repo" &>/dev/null; then
      gh release upload "$version" "${archives[@]}" --repo "$repo" --clobber
      # The notes list the component versions.
      gh release edit "$version" --notes-file "kubernetes-${version}.txt" --repo "$repo"
      echo "Updated release for Kubernetes ${version}"
    else
      gh release create "$version" --title "Kubernetes ${version}" --notes-file "kubernetes-${version}.txt" --repo "$repo" "${archives[@]}"
      echo "Released Kubernetes ${version}"
    fi
    ;;
  *)
    echo "usage: $0 build|publish <version> <dir>" >&2
    exit 2
    ;;
esac
