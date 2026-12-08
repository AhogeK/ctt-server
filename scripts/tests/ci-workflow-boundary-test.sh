#!/usr/bin/env bash
# Assert the optimized CI/Jenkins boundaries before they are edited.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

fail() { printf 'ci-boundary: FAIL %s\n' "$1" >&2; exit 1; }

ruby -ryaml -e '
  cfg = YAML.load_file(".github/workflows/ci.yml")
  on = cfg["on"] || cfg[true]
  abort("missing push trigger") unless on && on["push"]
  branches = on["push"]["branches"]
  abort("push branches=#{branches.inspect}, expected [\"master\"]") unless branches == ["master"]
  abort("pull_request trigger removed") unless on.key?("pull_request")
' || fail "CI push trigger must be master-only and PR CI must remain"

grep -q "string(name: 'RELEASE_REF'" Jenkinsfile || fail "Jenkinsfile has no RELEASE_REF parameter"
grep -q 'branch: "${params.RELEASE_REF}"' Jenkinsfile || fail "Jenkinsfile Checkout does not use RELEASE_REF"

printf 'ci-boundary: PASS\n'
