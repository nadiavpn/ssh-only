# dnstt-server (SlowDNS)

Static builds of upstream dnstt **v1.20260501.0**
(https://www.bamsoftware.com/git/dnstt.git, tag commit
`0c5c52a57d899c05428c116898941761a2ed83c2`). Upstream publishes no binaries
and the net2share mirror stops at v1.20241021.0, which lacks the fix below.

v1.20260501.0 fixes a server that keeps running but stops answering: a
failed `sendto` (for example with a full conntrack table) ended the send
loop while the receive loop went on. Now such errors are only logged, and
if a loop ever ends the process exits, so systemd restarts it. The wire
protocol is unchanged: existing SlowDNS client apps keep working.

| File | sha256 |
|------|--------|
| `dnstt-server-linux-amd64` | `5d8cbd72abf12bd04a50649204d9013605eb35213ffc508c8909d5254d349493` |
| `dnstt-server-linux-arm64` | `463e5f56bbb21c74028bbd32b9c22f9a3a5e52a3120f92e51a8c5dd6e6bff2d2` |

The same checksums are pinned in `scripts/lib/common.sh` and `install.sh`
(`asset_sha256`); a file that does not match is never installed.

Reproducible build (Go 1.27.4 from go.dev, modules checked against upstream
`go.sum`); building twice with an empty cache gives the same files:

```bash
git clone https://www.bamsoftware.com/git/dnstt.git && cd dnstt
git checkout v1.20260501.0
export GOTOOLCHAIN=local GOFLAGS=-mod=readonly CGO_ENABLED=0
for arch in amd64 arm64; do
  GOOS=linux GOARCH=$arch go build -trimpath -buildvcs=false \
    -ldflags='-s -w -buildid=' -o dnstt-server-linux-$arch ./dnstt-server
done
sha256sum dnstt-server-linux-*
```

The client binary offered by the SlowDNS menu (option 7) still comes from
net2share; client and server versions interoperate.
