# QLink v5.2.3 修复与发版门禁计划

- [ ] 第 1 步：C++ 主机引擎配置元数据防护（`src/confighttp.cpp` + `tests/unit/test_confighttp.cpp`，代码已改，待 CI 编译与单测验收）
- [x] 第 2 步：桌面端启动自愈清洗与 API 容错（`desktop/lib/profile.cjs`、`desktop/lib/sunshine-api.cjs`、`desktop/lib/engine.cjs`、`desktop/test/plan-b-regressions.test.cjs` — 已跑通 293 pass / 0 fail / 1 skip）
- [x] 第 3 步：修复 EasyTier 托管状态抖动与 `easytier-boot.json` 并发写 `EPERM`（`desktop/main.cjs`、`desktop/lib/easytier.cjs`、`desktop/test/plan-b-regressions.test.cjs` — 已跑通 294 pass / 0 fail / 1 skip）
- [x] 第 4 步：修正 UPnP 诊断文案与首页降噪（`desktop/lib/upnp.cjs`、`desktop/renderer/app.js`、`desktop/test/plan-b-regressions.test.cjs` — 已跑通 295 pass / 0 fail / 1 skip）
- [ ] 第 5 步：新增真实脏配置升级冒烟门禁（本地已实测真实 `sunshine.exe` + 脏 `sunshine.conf` 2.4s 就绪通过）并升版 `v5.2.3`，待云端 CI + 安装包门禁全绿验收
