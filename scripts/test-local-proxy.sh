#!/bin/sh
set -eu

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
artifacts="$repo_root/.artifacts"
proxy="$artifacts/module-proxy"
consumer="$artifacts/module-consumer"

for path in "$proxy" "$consumer" "$artifacts/mod-cache" "$artifacts/go-cache" "$artifacts/go-tmp"; do
	if [ -e "$path" ]; then
		chmod -R u+w "$path"
		rm -rf "$path"
	fi
done
mkdir -p "$consumer" "$artifacts/go-tmp"

proxy_url=$("$repo_root/scripts/build-local-proxy.py" "$proxy" v0.5.0)

cat >"$consumer/go.mod" <<'EOF'
module github.com/openjobspec/ojs-proto-package-smoke

go 1.24.0

require github.com/openjobspec/ojs-proto v0.5.0
EOF

cat >"$consumer/proto_test.go" <<'EOF'
package protosmoke

import (
	"testing"

	ojsv1 "github.com/openjobspec/ojs-proto/gen/go/ojs/v1"
)

func TestGeneratedPackage(t *testing.T) {
	job := &ojsv1.Job{Id: "job-smoke", Type: "smoke.test", Queue: "default"}
	if job.GetId() != "job-smoke" {
		t.Fatalf("generated Job getter returned %q", job.GetId())
	}
}
EOF

(
	cd "$consumer"
	export GOWORK=off
	export GOMODCACHE="$artifacts/mod-cache"
	export GOCACHE="$artifacts/go-cache"
	export GOTMPDIR="$artifacts/go-tmp"
	export GOPROXY="$proxy_url,https://proxy.golang.org,direct"
	export GONOSUMDB=github.com/openjobspec/ojs-proto
	go mod tidy
	go test ./... -count=1
)
