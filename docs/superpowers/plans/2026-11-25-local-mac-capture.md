# 本机HTTP/HTTPS抓包开关

用户授权实现本机抓包开关。方案使用SystemConfiguration更改启用网络服务的HTTP/HTTPS代理为127.0.0.1:当前端口，仅引擎ready后生效；保留并禁用PAC/WPAD/SOCKS以便明确路由，bypass原样保留。首次系统授权只在用户开启时请求。完整Proxies字典先保存本机0600备份；关闭/停止/退出恢复，仅恢复仍与本应用安装值一致的服务，冲突不覆盖；异常退出下次启动恢复。不会自动信任CA；HTTPS手动安装信任，非HTTP或绕过系统代理流量不保证捕获。

- [x] 纯配置策略先红绿：HTTP/HTTPS安装、保留其他字段、所有权比对、端口/损坏数据校验。
- [x] SystemProxyManager actor：授权、所有服务快照、事务commit/apply、失败回滚、正常和启动恢复。
- [x] App状态机/UI：抓取本机请求toggle、busy、ready后开启，停止先恢复再关引擎，退出等待恢复，恢复失败明确提示且备份保留。
- [x] 验证：纯策略测试、原生安全harness、Swift/strict/release及独立审查完成；未修改真实系统代理，真实授权和系统写入后的恢复生命周期仍需用户首次开启验证。
