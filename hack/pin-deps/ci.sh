#!/usr/bin/env bash
# CI steps of .github/workflows/test-go-dep-pins.yaml, which tests the Go
# dependency pins (K8S_GO_DEP_PINS in hack/kubernetes-v1.X, see pins-for.sh)
# before they are merged. Each step is a subcommand:
#
#   ci.sh versions            Print the matrix of Kubernetes versions to test.
#   ci.sh apply <version>     Apply that patch release's pins to the checkout
#                             in the current directory.
#   ci.sh vulncheck <dir>     Fail when the binaries reach a known vulnerability.
#   ci.sh unit <dir>          Run the Kubernetes unit tests (make test).
#   ci.sh integration <dir>   Run the Kubernetes integration tests, against etcd.
#   ci.sh e2e <dir>           Run the Kubernetes e2e tests on kind.
#   ci.sh release-tests <version>
#                             Clone a patch release, apply its pins and run the
#                             unit, integration and e2e tests; the release
#                             workflow runs it before publishing binaries built
#                             from source.
#   ci.sh release-versions    Print the release workflow's matrix of versions
#                             to build, each with its runner.
#   ci.sh report              Sum up the job results for the required check.
set -euo pipefail

deps_dir="$(cd "$(dirname "$0")" && pwd)"
repo_dir="$(cd "${deps_dir}/../.." && pwd)"

# entries_of <overlay file>: its K8S_GO_DEP_PINS entries, one per line.
entries_of() {
  # shellcheck disable=SC1090
  bash -ec 'source "$1"; [ -z "${K8S_GO_DEP_PINS+x}" ] || printf "%s\n" "${K8S_GO_DEP_PINS[@]}"' _ "$1"
}

# released <minor>: its stable patch releases, oldest first.
released() {
  local tags
  # A failed lookup must fail the job: skipping the minor would let the
  # required check pass without testing anything.
  if ! tags=$(git ls-remote --tags --refs https://github.com/kubernetes/kubernetes.git "${1}.*"); then
    echo "Error: failed to list the Kubernetes ${1} releases" >&2
    exit 1
  fi
  echo "$tags" | sed 's#.*refs/tags/##' | grep -E "^${1//./\\.}\.[0-9]+$" | sort -V || true
}

# Prints {"version":["v1.36.6","v1.36.7"]}: the Kubernetes patch releases to test.
#   BASE_REF set (pull requests): for each minor version whose pin entries
#     differ from BASE_REF, the "since" version of each new or changed entry
#     (which must be released) and the latest patch release, which inherits
#     every entry. When
#     pin-go-deps.sh or pins-for.sh differ, the latest patch release of every
#     minor version with pins.
#   ONLY_VERSION set (manual runs): that version, e.g. v1.36.6, or the latest
#     patch release of a minor version, e.g. v1.36, with or without pins.
cmd_versions() {
  cd "$repo_dir"
  local all_changed=false old_overlay overlay minor new_entries old_entries changed releases latest since
  if [ -n "${BASE_REF:-}" ] && ! git diff --quiet "${BASE_REF}" -- hack/pin-deps/pin-go-deps.sh hack/pin-deps/pins-for.sh; then
    all_changed=true
  fi
  old_overlay=$(mktemp)
  # shellcheck disable=SC2064
  trap "rm -f '$old_overlay'" EXIT

  if [ -n "${ONLY_VERSION:-}" ]; then
    if [[ "$ONLY_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      released "${ONLY_VERSION%.*}" | grep -qx "$ONLY_VERSION" || { echo "Error: Kubernetes ${ONLY_VERSION} is not released" >&2; exit 1; }
      echo "$ONLY_VERSION"
    elif [[ "$ONLY_VERSION" =~ ^v[0-9]+\.[0-9]+$ ]]; then
      released "$ONLY_VERSION" | tail -1
    else
      echo "Error: '${ONLY_VERSION}' is neither a minor (v1.36) nor a patch (v1.36.7) version" >&2
      exit 1
    fi | jq -Rsc '{version: (split("\n") | map(select(length > 0)))}'
    return
  fi

  for overlay in hack/kubernetes-v*; do
    minor="${overlay#hack/kubernetes-}"
    new_entries=$(entries_of "$overlay")
    old_entries=""
    if [ -n "${BASE_REF:-}" ] && git show "${BASE_REF}:${overlay}" > "$old_overlay" 2>/dev/null; then
      old_entries=$(entries_of "$old_overlay")
    fi
    changed=""
    if [ -n "${BASE_REF:-}" ]; then
      # entries that are new or changed in this pull request, also when the
      # pin tooling changes too: their <since> releases must be tested
      changed=$(comm -23 <(echo "$new_entries" | sed '/^$/d' | sort -u) <(echo "$old_entries" | sed '/^$/d' | sort -u))
    fi
    if [ -n "${BASE_REF:-}" ] && [ "$all_changed" = false ]; then
      [ "$new_entries" != "$old_entries" ] || continue
    else
      [ -n "$new_entries" ] || continue
    fi

    releases=$(released "$minor")
    latest=$(echo "$releases" | tail -1)
    if [ -z "$latest" ]; then
      if [ -n "$changed" ]; then
        echo "Error: ${overlay} has new pins, but Kubernetes ${minor} has no release yet to test them on; add them once it has" >&2
        exit 1
      fi
      echo "Kubernetes ${minor} has no release yet, skipping" >&2
      continue
    fi
    echo "$latest"
    for since in $(echo "$changed" | sed '/^$/d; s/:.*//' | sort -u); do
      if ! echo "$releases" | grep -qx "$since"; then
        # Its pins apply to no released version, so nothing could test them.
        echo "Error: ${overlay} has pins from Kubernetes ${since}, which is not released yet; add them once it is" >&2
        exit 1
      fi
      echo "$since"
    done
  done | sort -uV | jq -Rsc '{version: (split("\n") | map(select(length > 0)))}'
}

# Applies the pins of that patch release (pins-for.sh) to the Kubernetes
# checkout in the current directory; does nothing when none apply.
cmd_apply() {
  local version="${1:?usage: $0 apply <kubernetes version, e.g. v1.36.7>}" pins
  pins=$("${deps_dir}/pins-for.sh" "$version")
  echo "Go dependency pins for Kubernetes ${version}: ${pins:-none}"
  "${deps_dir}/pin-go-deps.sh" "$pins"
}

# Fails when the Kubernetes binaries of the source tree reach any known
# vulnerability (govulncheck reports only code the binaries can call). Run it
# with the Go version the release builds with, so the stdlib is checked too.
# The report, with the version that fixes each one (the pin to add; stdlib ones
# need a Kubernetes release with a newer Go), goes to stdout, to
# GITHUB_STEP_SUMMARY when set, and as error annotations under GITHUB_ACTIONS.
# Env: GOVULNCHECK_VERSION (default v1.10.0).
cmd_vulncheck() {
  local k8s_dir="${1:?usage: $0 vulncheck <kubernetes source dir>}"
  local work count id aliases module version fixed
  work=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" EXIT

  GOWORK=off GOBIN="${work}/bin" go install "golang.org/x/vuln/cmd/govulncheck@${GOVULNCHECK_VERSION:-v1.10.0}"
  echo "Scanning the Kubernetes binaries in ${k8s_dir} with $(go version)..." >&2
  (cd "$k8s_dir" && "${work}/bin/govulncheck" -format json \
    ./cmd/kube-apiserver ./cmd/kube-controller-manager ./cmd/kube-scheduler \
    ./cmd/kubelet ./cmd/kubeadm ./cmd/kubectl) > "${work}/scan.json"

  # One line per reachable vulnerability and module: id, aliases, module, version, fix.
  jq -rs '
    (map(select(.osv) | .osv | {key: .id, value: ((.aliases // []) | unique | join(", "))}) | from_entries) as $aliases
    | map(select(.finding and .finding.trace[0].function) | .finding
        | {id: .osv, module: .trace[0].module, version: .trace[0].version, fixed: (.fixed_version // "none")})
    | unique
    | .[]
    | [.id, (($aliases[.id] // "") | if . == "" then "-" else . end), .module, .version, .fixed] | @tsv' \
    "${work}/scan.json" > "${work}/findings.tsv"

  count=$(cut -f1 "${work}/findings.tsv" | sort -u | grep -c . || true)
  {
    if [ "$count" -gt 0 ]; then
      echo "**${count} reachable vulnerabilities.** Pin each module to its fixed version in the overlay; stdlib ones need a Kubernetes release with a newer Go."
      echo
      echo "| ID | Aliases | Module | Version | Fixed in |"
      echo "| --- | --- | --- | --- | --- |"
      while IFS=$'\t' read -r id aliases module version fixed; do
        echo "| [${id}](https://pkg.go.dev/vuln/${id}) | ${aliases} | ${module} | ${version} | ${fixed} |"
      done < "${work}/findings.tsv"
    else
      echo "No reachable vulnerabilities."
    fi
  } > "${work}/report.md"

  cat "${work}/report.md"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    cat "${work}/report.md" >> "$GITHUB_STEP_SUMMARY"
  fi
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    while IFS=$'\t' read -r id _ module version fixed; do
      echo "::error title=${id} in ${module}::${module} ${version} reaches ${id} (https://pkg.go.dev/vuln/${id}); fixed in ${fixed}"
    done < "${work}/findings.tsv"
  fi
  [ "$count" -eq 0 ]
}

# go test runs go vet before the tests. A pin can raise the go directive (for
# example x/net >= v0.60.0 needs go 1.26), which turns on newer vet checks that
# the unchanged Kubernetes source of an older minor fails. Upstream runs vet in
# a separate verify job, so it is off here for the unit and integration tests.
no_vet_goflags() {
  echo "${GOFLAGS:+${GOFLAGS} }-vet=off"
}

# Runs the Kubernetes unit tests, as upstream's pull-kubernetes-unit does.
# make test runs them with -race and a 180s timeout per package; some packages
# (apimachinery's cbor fuzz tests, ~90s alone) exceed that on a shared runner,
# so the default here is 600s.
# Env: WHAT to narrow them to packages (see make test), KUBE_TIMEOUT.
cmd_unit() {
  local k8s_dir="${1:?usage: $0 unit <kubernetes source dir>}"
  cd "$k8s_dir"
  GOFLAGS="$(no_vet_goflags)" KUBE_TIMEOUT="${KUBE_TIMEOUT:--timeout=600s}" make test
}

# Runs the Kubernetes integration tests, as upstream's
# pull-kubernetes-integration does: the API server and controllers in the test
# process against a real etcd, which hack/install-etcd.sh puts into
# third_party/etcd. Env: WHAT to narrow them to packages.
cmd_integration() {
  local k8s_dir="${1:?usage: $0 integration <kubernetes source dir>}"
  cd "$k8s_dir"
  ./hack/install-etcd.sh
  PATH="${PWD}/third_party/etcd:${PATH}" GOFLAGS="$(no_vet_goflags)" make test-integration
}

# Runs the Kubernetes e2e tests on kind with kind's hack/ci/e2e-k8s.sh (the
# script upstream's kind jobs run), building the node image from the source
# tree, so its pins are what gets tested. By default it runs the specs of
# upstream's pull-kubernetes-e2e-kind presubmit (no feature, slow, serial,
# disruptive or flaky ones) plus the whole conformance suite, serial ones
# included. The specs run in parallel ginkgo processes; ginkgo still runs the
# [Serial] ones one at a time.
# Env: KIND_VERSION (default v0.33.0), ARTIFACTS (test results), LABEL_FILTER
# to pick other specs, GINKGO_PARALLEL=n to run everything sequentially,
# FOCUS/SKIP (see e2e-k8s.sh).
cmd_e2e() {
  local k8s_dir="${1:?usage: $0 e2e <kubernetes source dir>}"
  local kind_version="${KIND_VERSION:-v0.33.0}" tools_dir release expected
  export GINKGO_PARALLEL="${GINKGO_PARALLEL:-y}"
  export LABEL_FILTER="${LABEL_FILTER:-(Feature: isEmpty && !Slow && !Serial && !Disruptive && !Flaky) || Conformance}"
  tools_dir=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf '$tools_dir'" EXIT

  release="https://github.com/kubernetes-sigs/kind/releases/download/${kind_version}"
  curl -fsSLo "${tools_dir}/kind" "${release}/kind-linux-amd64"
  expected=$(curl -fsSL "${release}/kind-linux-amd64.sha256sum" | cut -d' ' -f1)
  echo "${expected}  ${tools_dir}/kind" | sha256sum -c -
  chmod +x "${tools_dir}/kind"
  curl -fsSLo "${tools_dir}/e2e-k8s.sh" "https://raw.githubusercontent.com/kubernetes-sigs/kind/${kind_version}/hack/ci/e2e-k8s.sh"

  raise_inotify_limits
  export PATH="${tools_dir}:${PATH}"
  cd "$k8s_dir"
  bash "${tools_dir}/e2e-k8s.sh"
}

# The kind nodes and every container in them share the host's inotify limits.
# Ubuntu 26.04 runners allow 128 instances per user, which the e2e specs
# exhaust ("failed to create fsnotify watcher: too many open files" from
# kubectl logs). Raises them, never lowers them.
raise_inotify_limits() {
  local key want have
  for key in fs.inotify.max_user_instances=8192 fs.inotify.max_user_watches=524288; do
    want="${key#*=}"
    have=$(sysctl -n "${key%=*}")
    if [ "$have" -lt "$want" ] && ! sudo -n sysctl -w "$key"; then
      echo "Warning: ${key%=*} is ${have}, could not raise it to ${want}; e2e specs may fail with 'too many open files'" >&2
    fi
  done
}

# Clones the patch release into a temporary directory, applies its pins with
# the Go version it builds with (GOTOOLCHAIN from .go-version) and runs the
# unit, integration and e2e tests on it, one after another; the first failure
# stops them. Env: as for e2e; ARTIFACTS defaults to ./e2e-artifacts/<version>.
cmd_release_tests() {
  local version="${1:?usage: $0 release-tests <kubernetes version, e.g. v1.36.7>}"
  local artifacts="${ARTIFACTS:-${PWD}/e2e-artifacts/${version}}" rc=0
  release_tests_work=$(mktemp -d)
  # Also on an early exit, e.g. a failed clone; a cleanup failure only warns,
  # so it cannot turn passed tests into failed ones.
  trap 'chmod -R u+w "$release_tests_work" 2>/dev/null; rm -rf "$release_tests_work" 2>/dev/null || echo "Warning: could not remove ${release_tests_work}" >&2' EXIT
  local work="$release_tests_work"
  git -c advice.detachedHead=false clone -b "$version" --depth=1 https://github.com/kubernetes/kubernetes.git "${work}/kubernetes"
  # Not "( ... ) || rc=$?": bash ignores set -e inside anything left of ||, so
  # a failed pin step would go unnoticed and the tests would pass on unpinned
  # source. Each step must stop the subshell; each test suite runs in its own
  # subshell since they change directory.
  set +e
  (
    set -e
    cd "${work}/kubernetes"
    GOTOOLCHAIN="go$(cat .go-version)"
    export GOTOOLCHAIN
    cmd_apply "$version"
    echo "Kubernetes ${version}: unit tests"
    ( cmd_unit "${work}/kubernetes" )
    echo "Kubernetes ${version}: integration tests"
    ( cmd_integration "${work}/kubernetes" )
    echo "Kubernetes ${version}: e2e tests"
    ( ARTIFACTS="$artifacts" cmd_e2e "${work}/kubernetes" )
  )
  rc=$?
  set -e
  return "$rc"
}

# Prints {"include":[{"version":"v1.36.7","runner":"large-8_32"}, ...]}: the
# Kubernetes patch releases .github/workflows/release.yaml builds, one job each.
# A version with Go dependency pins is built from source and tested (unit,
# integration, e2e), so it gets a large-8_32 runner; the others only download binaries, on ubuntu-latest.
# Env: KUBERNETES_VERSION_INPUT (only that version, rebuilt even when its
# release exists), else the stable releases on PAGE/PER_PAGE (default 1/50) of
# kubernetes/kubernetes from minor version 1.MIN_MINOR (default 28) on, without
# an existing release unless FORCE=true; REPO (owner/name) and GH_TOKEN to look
# up existing releases.
cmd_release_versions() {
  cd "$repo_dir"
  local force="${FORCE:-false}" min_minor="${MIN_MINOR:-28}" versions version runner view pins auth=()
  if ! [[ "$min_minor" =~ ^[0-9]+$ ]]; then
    echo "Error: kubernetes_minor_version must be a number, e.g. 34, got: ${min_minor}" >&2
    exit 1
  fi
  if [ -n "${KUBERNETES_VERSION_INPUT:-}" ]; then
    if ! [[ "$KUBERNETES_VERSION_INPUT" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "Error: kubernetes_version must look like v1.36.7, got: ${KUBERNETES_VERSION_INPUT}" >&2
      exit 1
    fi
    versions="$KUBERNETES_VERSION_INPUT"
    force=true
  else
    if [ -n "${GH_TOKEN:-}" ]; then
      auth=(-H "Authorization: Bearer ${GH_TOKEN}")
    fi
    if ! versions=$(curl -fsS "${auth[@]}" "https://api.github.com/repos/kubernetes/kubernetes/releases?page=${PAGE:-1}&per_page=${PER_PAGE:-50}" \
      | jq -r '.[] | select(.tag_name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) | .tag_name' | sort -V); then
      echo "Error: failed to list the Kubernetes releases" >&2
      exit 1
    fi
  fi

  for version in $versions; do
    [[ "$version" =~ ^v([0-9]+)\.([0-9]+)\. ]]
    if [ "${BASH_REMATCH[1]}" -eq 1 ] && [ "${BASH_REMATCH[2]}" -lt "$min_minor" ]; then
      continue
    fi
    if [ ! -f "hack/kubernetes-${version%.*}" ]; then
      echo "No versions file for Kubernetes ${version}, skipping" >&2
      continue
    fi
    if [ "$force" != true ]; then
      # Build only a version GitHub says has no release: any other failure to
      # look it up (token, network, rate limit) must not rebuild existing ones.
      if view=$(gh release view "$version" --repo "${REPO:?REPO is required}" 2>&1 >/dev/null); then
        continue
      fi
      if [ "$view" != "release not found" ]; then
        echo "Error: failed to check whether Kubernetes ${version} has a release: ${view}" >&2
        exit 1
      fi
    fi
    # On its own line, so a broken overlay stops here once.
    pins=$("${deps_dir}/pins-for.sh" "$version")
    runner=ubuntu-latest
    if [ -n "$pins" ]; then
      runner=large-8_32
    fi
    echo "Kubernetes ${version}: building on ${runner}" >&2
    jq -nc --arg version "$version" --arg runner "$runner" '{version: $version, runner: $runner}'
  done | jq -sc '{include: .}'
}

# Fails when a job failed or was cancelled, with an error annotation naming it
# and where to find the cause; skipped jobs pass (no pins to test, or
# vulncheck-only). Env: DETECT, VULNCHECK, UNIT, INTEGRATION, E2E: the job results.
cmd_report() {
  local failed=0
  report_job() { # <result> <job name> <where to look>
    case "$1" in
      success | skipped) ;;
      *)
        echo "::error title=$2 ${1}::$2 ${1}: $3"
        failed=1
        ;;
    esac
  }
  if [ "${DETECT:-}" != success ]; then
    echo "::error title=detect ${DETECT:-}::detect ${DETECT:-did not run}: see its log, it lists the versions to test"
    failed=1
  fi
  report_job "${VULNCHECK:-}" "K8s vulnerability check" "see its annotations for the reachable vulnerabilities and the versions to pin"
  report_job "${UNIT:-}" "K8s unit tests" "see its log for the failing packages"
  report_job "${INTEGRATION:-}" "K8s integration tests" "see its log for the failing packages"
  report_job "${E2E:-}" "K8s e2e tests" "see its log and the e2e-<version> artifact (junit_01.xml) for the failing specs"
  if [ "$failed" -eq 0 ]; then
    echo "All Go dependency pin checks passed (or had nothing to test)."
  fi
  return "$failed"
}

cmd="${1:-}"
shift || true
case "$cmd" in
  versions | apply | vulncheck | unit | integration | e2e | report) "cmd_${cmd}" "$@" ;;
  release-tests) cmd_release_tests "$@" ;;
  release-versions) cmd_release_versions "$@" ;;
  *)
    echo "usage: $0 versions | apply <version> | vulncheck <dir> | e2e <dir> | unit <dir> | integration <dir> | release-tests <version> | release-versions | report" >&2
    exit 2
    ;;
esac
