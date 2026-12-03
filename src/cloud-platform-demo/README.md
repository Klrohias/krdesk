# krdesk 云平台 Demo

需要 Go 1.26.3 或更高版本，以及启用 CGO 的 C 编译环境。服务用 Fiber 提供 HTTP 接口，用 GORM 将账号、会话和设备登记保存在 SQLite。管理页使用原生 HTML、CSS 和 JavaScript，随 Go 可执行文件嵌入。

```sh
cd src/cloud-platform-demo
go run .
```

打开 [本机管理页](http://127.0.0.1:8080)，创建账号并登录。可将当前浏览器注册为测试设备，再从列表删除或通过「反注册」移除当前浏览器登记。客户端可使用同一账号调用 [云平台 API](../../docs/protocol/cloud-platform.md)。

`-addr` 设置监听地址，默认 `127.0.0.1:8080`。`-db` 设置 SQLite 文件路径，默认 `data/krdesk.sqlite`。跨设备使用时，在服务前配置 HTTPS。当前 demo 开放自助注册，适合本地开发或受控测试环境。

跨网 P2P 需要可达的 UDP STUN 服务。使用 `-stun 0.0.0.0:3478 -stun-url stun:cloud.example.com:3478` 启用内置 STUN 并向客户端公布实际可达地址，也可以仅用 `-stun-url` 指向已有 STUN 服务。更多说明见 [P2P 协议](../../docs/protocol/p2p.md)。
