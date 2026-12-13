# tsnet 桥（vendored 副本）

`tsbridge/bridge.go` + `go.mod` + `go.sum` 是从
`~/workspace/home-hub-tsnet/` 原样复制进来的（电脑端 sidecar 和
手机端 gomobile 共用同一份桥）。复制进 iOS 仓库是为了让
GitHub Actions 能自包含构建：CI 里 `gomobile bind -target=ios`
出 `Frameworks/Tsbridge.xcframework` 再链进工程（见
`.github/workflows/build-ios.yml`），xcframework 本身不入库。

改桥时两边同步：先改 `home-hub-tsnet/tsbridge/bridge.go`，
再把 bridge.go / go.mod / go.sum 拷过来覆盖，保持逐字一致。
