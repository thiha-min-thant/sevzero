#!/usr/bin/env bash
# Builds jp/jp: a few lines of Go around the jsonpath package that kubectl
# itself uses, so that the stand-in evaluates a check's templates the way
# kubectl would. The package is taken from a pinned tag of client-go at
# build time and is not kept in this repository.
#
# Needs git, go and a connection to github.com.
set -euo pipefail

TAG=${CLIENT_GO_TAG:-v0.33.0}
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

git clone -q --depth 1 --branch "$TAG" https://github.com/kubernetes/client-go "$work/client-go"
rm -rf "$here/jp/jsonpath" "$here/jp/template"
mkdir -p "$here/jp/jsonpath" "$here/jp/template"
cp "$work/client-go/util/jsonpath/"{doc,jsonpath,node,parser}.go "$here/jp/jsonpath/"
cp "$work/client-go/third_party/forked/golang/template/"*.go "$here/jp/template/"
# The package imports its helper by client-go's path; here it is a neighbour.
for f in "$here"/jp/jsonpath/*.go; do
  sed 's#"k8s.io/client-go/third_party/forked/golang/template"#"jp/template"#' "$f" >"$f.tmp"
  mv "$f.tmp" "$f"
done
(cd "$here/jp" && GOFLAGS=-mod=mod GOPROXY=off go build -o jp .)
echo "built $here/jp/jp from client-go $TAG"
