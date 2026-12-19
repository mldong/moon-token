# moon-token

MoonBit 生态的**登录态 / 会话标准件**：DDD 分层、async-first 契约、零第三方运行时依赖
（只依赖官方 `moonbitlang/async`——它现已是转发到编译器自带 `core/async` 实验包的薄 shim）。
本包是**核心**——应用层用例、领域模型与裁决、路由守卫、领域事件、token 生成风格。

存储契约与内存适配器在同家族的 [`mldong/moon-token-store`](https://mooncakes.io/docs/mldong/moon-token-store)。
本包自己依赖它，但 **MoonBit 的传递依赖对调用方不自动可见**：只要你的代码写到 `@port`／`@mem`，
下面那一行 `moon add` 就必须带上，漏了会在 `moon check` 报 `containing module is not imported`。

```bash
moon update
moon add mldong/moon-token
moon add mldong/moon-token-store  # 引用 @port / @mem 就要显式装，别指望核心包替你带
moon add moonbitlang/async      # 核心包已依赖它；你的包要用 async test/fn 仍需显式装并 import
```

在你的 MoonBit 项目中，将下面“五分钟跑通”的代码保存为 `token_example_test.mbt`，
并在同目录的 `moon.pkg` 中写入以下配置：

```text
import {
  "mldong/moon-token/app" @app,
  "mldong/moon-token/style" @style,
  "mldong/moon-token-store/port" @port,
  "mldong/moon-token-store/memory" @mem,
  "moonbitlang/async",
} for "test"
```

`moon add` 声明模块依赖，`import` 让本包代码可以使用它；异步测试需要显式导入 `moonbitlang/async`。
`for "test"` 对应本例的测试文件；把实现放到普通 `.mbt` 源文件时，移除该限定。
要用路由守卫就再加一行 `"mldong/moon-token/guard" @guard`。

宿主工程自己的包名若也叫 `app`，上面的 `@app` 会撞名（常见报错是 `TokenAuth is undefined`），
把别名换成一个不重名的（如 `@token_app`）即可。

## 它解决什么

| 能力 | 说明 |
|---|---|
| 双向映射 | `token → login_id` 正查 + `login_id → token 族` 反查；踢人/顶人/在线列表全靠反查 |
| 精确反馈 | 被踢 / 被顶 / 过期 / 闲置超时 / 无 token / 伪造 / refresh 重放——**七种原因各报各的**，绝不塌成"未登录" |
| 两种踢人粒度 | `kickout(login_id, device?)` 按账号+设备，`kickout_token(token)` 只撤那一枚；按枚那一支把绑定的 refresh 一并作废，同设备其余会话不动 |
| 并发三态 | `Coexist`（默认共存）/ `Supersede`（顶人下线）/ `Shared`（同设备共用一枚） |
| 双层时效 | 签发时效 `timeout` + 活跃时效 `active_timeout`（**只在 `renewal = IdleMark` 档判**，默认 `SlideOnAccess` 不看它）；"记住我"是长时效档 |
| 全量轮转 | `rotate` 换新整对，旧 access 与旧 refresh 同时失效；**不校验绑定 access 是否存活**（那是必现缺陷的来源） |
| 滑动续期 | `SlideOnAccess`（带 60s 节流窗）/ `IdleMark`（活跃标记） |
| 多账号体系 | `realm` 维度实例化，键位前缀隔离 |
| 可插拔存储 | async 仓储端口 + 意图补丁 `FamilyPatch`，换后端不改业务代码 |
| 守卫 DSL | 路径模式 + 豁免 + 追加断言，纯逻辑、不绑定任何 web 框架 |
| 领域事件 | 7 个事实事件，**落库后** fire，观察者异常不影响主流程 |
| 可注入时钟 | 时效类特性不需要真等；测试与演示都靠它 |

## 常用 API 速查

一个 `TokenAuth` 实例上的主要入口（以下均为 `async`；完整清单以源码里的 `pub`
声明为准，深度用法见下方文档表）：

| 场景 | 入口 |
|---|---|
| 登录 | `login(login_id, device?, remember?, extra?) -> LoginResult` |
| 校验 | `check_login(token) -> String`（失败按精确原因抛）、`is_login(token) -> Bool` |
| 注销 | `logout(token)`、`logout_by_id(login_id) -> Int` |
| 踢人 | `kickout(login_id, device?) -> Int`（账号+设备）、`kickout_token(token) -> Int`（单枚） |
| 顶人下线 | `supersede(login_id, device?) -> Int` |
| 轮转/刷新 | `rotate(refresh_token) -> LoginResult`（整对换新，旧对同废） |
| 在线列表 | `list_online(filter, cursor, limit) -> SessionPage`＋`load_online(page)` |
| 权限/角色 | `has_permission`／`has_role` 返回 `Bool`；`check_permission`／`check_role` 抛缺失项 |
| 封禁 | `disable(login_id, duration, reason?, operator?)`、`undo_disable(login_id)` |

## 五分钟跑通

```moonbit
pub(all) struct DemoPerms {
  permissions : Array[String]
  roles : Array[String]
}

// 业务只负责"给数"，AND/OR 裁决在库里
pub impl @port.PermissionProvider for DemoPerms with fn get_permissions(
  self,
  _login_id,
  _device,
  _extra,
) {
  self.permissions
}

pub impl @port.PermissionProvider for DemoPerms with fn get_roles(self, _login_id, _device, _extra) {
  self.roles
}

pub impl @port.PermissionProvider for DemoPerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  _extra,
) {
  false
}

pub extend DemoPerms with @port.PermissionProvider::{
  get_permissions,
  get_roles,
  is_super_admin,
}

fn new_auth() -> @app.TokenAuth[@mem.MemoryStore, DemoPerms] {
  let p : DemoPerms = { permissions: ["user:info"], roles: ["user"] }
  @app.TokenAuth::new(
    "user",                          // realm：账号体系
    @app.TokenConfig::default(),     // 十三项配置，默认值即推荐值
    @mem.MemoryStore::new("user"),   // 存储端口；换后端只改这一处
    p,
    @style.opaque_style(),           // token 生成；取不到平台熵即 abort
  )
}

async fn flow() -> (String, String) raise {
  let auth = new_auth()
  let result = auth.login("u1", device="pc")             // 一次签发 access + refresh 整对
  let login_id = auth.check_login(result.token)          // 通过给 login_id
  auth.kickout("u1", device="pc") |> ignore
  let reason = auth.check_login(result.token) catch {
    err => err.message()
  }
  (login_id, reason)
}

async test "被踢方拿到的是 KickedOut，不是笼统未登录" {
  let (login_id, reason) = flow()
  assert_eq(login_id, "u1")
  assert_eq(reason, "not login: KickedOut")
}
```

在 `token_example_test.mbt` 所在目录执行：

```bash
moon check --target wasm
moon test --target wasm token_example_test.mbt
```

测试应通过，并分别断言登录号为 `u1`、被踢后的原因为 `not login: KickedOut`。
注意 `wasm-gc` 档对 `async test` 的行为随工具链漂移——旧代静默丢弃（显示 0 条、退出码 0），当前代直接编译失败（退出码非 0）——跑测试一律用默认 wasm 档。

### 守卫最小形状

路由守卫是纯逻辑，不绑定任何 web 框架；请求信息由两个闭包供给（取路径、取头）。
在 `moon.pkg` 的 import 里加一行 `"mldong/moon-token/guard" @guard` 即可用：

```moonbit
test "守卫最小形状：match 圈保护面，not_match 挖豁免（豁免优先）" {
  let route_guard = @guard.RouteGuard::new()
    .match_pattern("/api/**")
    .not_match_pattern("/api/public/**")
  assert_eq(route_guard.rule_count(), 2)
  assert_eq(@guard.matches_path("/api/**", "/api/user/info"), true)
  assert_eq(@guard.matches_path("/api/public/**", "/api/public/ping"), true)
}
```

豁免优先于保护面：`/api/public/ping` 同时命中两条模式，裁决为放行且**没有主体**。
`check(...)` 可在登录校验之后追加权限断言。怎么挂到 HTTP 处理器（token 从哪个头取、
失败怎么拿到精确原因），见[路由守卫文档](https://github.com/mldong/moon-token/blob/master/docs/route-guard.md)。

### 十三项配置速查

`@app.TokenConfig::default()` 的默认值即推荐值；每个值为什么是这个数，见
[配置与默认值](https://github.com/mldong/moon-token/blob/master/docs/configuration.md)。

| 配置 | 默认 | 说明 |
|---|---|---|
| `token_name` | `Authorization` | 守卫取 token 的头名 |
| `token_prefix` | `""` | 读取侧剥前缀；空串＝裸值 |
| `timeout` | `6h` | access 签发时效 |
| `remember_timeout` | `30d` | "记住我"长时效档 |
| `active_timeout` | `0`（不限） | 活跃时效；仅 `renewal = IdleMark` 档判 |
| `renewal` | `SlideOnAccess` | 滑动续期档位 |
| `renew_min_interval` | `60s` | 续期节流窗，避免每次访问都写回存储 |
| `kick_grace` | `5min` | 被踢/注销后的保留窗（能报 KickedOut 而非 UnknownToken 的原因） |
| `concurrent` | `Coexist` | 并发策略：`Coexist` / `Supersede` / `Shared` |
| `refresh_timeout` | `30d` | refresh 时效 |
| `max_sessions` | `12` | 同账号活会话上限；`-1`＝不限，超限按登录时刻淘汰最早的 |
| `overflow_exit` | `Logout` | 被上限剔掉那枚的下线方式：`Logout` / `Kick` / `Supersede` |
| `super_bypass` | `true` | 超管免权限校验、不免登录 |

改配置就是改字段（`pub(all) mut`），不用另找构造器：

```moonbit
test "配置：按需改四个最常动的字段" {
  let config = @app.TokenConfig::default()
  config.timeout = @port.Duration::from_hours(2L)            // access 签发时效
  config.active_timeout = @port.Duration::from_minutes(30L)  // 活跃时效；0 = 不限
  config.max_sessions = 3                                    // 同账号活会话上限；-1 = 不限
  config.concurrent = @port.Supersede                        // 顶人下线
  assert_eq(config.timeout_ms(), 7_200_000L)
  assert_eq(config.max_sessions, 3)
}
```

## 文档

用法、机制与取舍都在仓库的 `docs/` 下（mooncakes 只渲染本模块 README，所以链接给的是 GitHub 绝对地址）：

| 文档 | 讲什么 |
|---|---|
| [快速开始](https://github.com/mldong/moon-token/blob/master/docs/quick-start.md) | 装好、五分钟跑通一条完整链 |
| [核心概念](https://github.com/mldong/moon-token/blob/master/docs/concepts.md) | realm、整对 token、反查族、双层时效、五种键位 |
| [登录与并发策略](https://github.com/mldong/moon-token/blob/master/docs/login-and-concurrency.md) | 三态策略各自跑出来是什么样 |
| [会话与踢人](https://github.com/mldong/moon-token/blob/master/docs/session-management.md) | 在线列表、附加态、踢/顶/封禁/宽窗 |
| [刷新与轮转](https://github.com/mldong/moon-token/blob/master/docs/refresh-rotation.md) | 全量轮转语义、重放防护、为什么不校验 access 存活 |
| [权限与角色](https://github.com/mldong/moon-token/blob/master/docs/permissions.md) | SPI 供数、`has_*` 与 `check_*`、AND/OR |
| [路由守卫](https://github.com/mldong/moon-token/blob/master/docs/route-guard.md) | 模式匹配、豁免优先级、怎么挂到 HTTP 上 |
| [领域事件](https://github.com/mldong/moon-token/blob/master/docs/events.md) | 7 个事件、码值表、落库后 fire |
| [错误词汇表](https://github.com/mldong/moon-token/blob/master/docs/error-vocabulary.md) | 七种原因 + 六类错误，响应码映射建议 |
| [配置与默认值](https://github.com/mldong/moon-token/blob/master/docs/configuration.md) | 每个默认值为什么是这个数 |
| [时钟与熵源](https://github.com/mldong/moon-token/blob/master/docs/clock-and-entropy.md) | 注入时钟、三档熵源与 `abort` 守卫 |
| [存储端口](https://github.com/mldong/moon-token/blob/master/docs/storage-port.md) | 怎么写自己的后端 |
| [测试指南](https://github.com/mldong/moon-token/blob/master/docs/testing.md) | 三场景怎么落地、假绿长什么样 |
| [数据模型](https://github.com/mldong/moon-token/blob/master/docs/data-model.md) | 六类记录字段、关系、TTL 公式、Redis/SQL 物理映射、变更纪律 |
| [常见问题](https://github.com/mldong/moon-token/blob/master/docs/faq.md) | 集群、多 realm、与 JWT 的取舍、边界 |

可运行示例（手写十行路由的 HTTP 门面＋13 步 curl 剧本；另有免端口、跑完即退的 one-shot 演示）：
[`examples/cmd/main`](https://github.com/mldong/moon-token/tree/master/examples/cmd/main)、
[`examples/cmd/oneshot`](https://github.com/mldong/moon-token/tree/master/examples/cmd/oneshot)。

## 升级注意

批量注销、踢人和顶下线会同时撤销绑定的 refresh，旧 refresh 不能恢复登录。普通 realm 的会话键位不变；包含 `%`、`:`、`*`、`?`、`[`、`]`、反斜杠的旧 realm 会话需重新登录。

自定义存储后端需同步 `FamilyPatch::TouchExpire`，参数为 `(login_id, device, token, logical_expire_at, login_time, key_expire_at)`；最后的 `key_expire_at` 是物理回收时刻（逻辑到期点加 `kick_grace` 保留窗，由核心算好传入），后端不能拿逻辑到期点顶替它，否则保留窗作废。

## 边界（v1）

- **本模块不带存储实现**：内存适配器在同家族的 `mldong/moon-token-store`
  （`moon add mldong/moon-token-store`），进程重启状态清零。持久化在同家族的
  [`mldong/moon-token-store-file`](https://mooncakes.io/docs/mldong/moon-token-store-file)
  （`moon add mldong/moon-token-store-file`，内存为主 + 写穿透，零 Redis、零 MySQL），
  跨进程跨实例共享在
  [`mldong/moon-token-store-redis`](https://mooncakes.io/docs/mldong/moon-token-store-redis)
  （`moon add mldong/moon-token-store-redis`），框架适配在
  [`mldong/moon-token-moonback`](https://mooncakes.io/docs/mldong/moon-token-moonback)
  （`moon add mldong/moon-token-moonback`）；SQL 后端仍是同一个端口上的口子，暂不排期——
  换哪一档后端，业务代码与端口都不动。
- **熵源分档**：默认 `opaque_style()` 取平台熵，取不到即 `abort`，绝不静默回落到固定种子。
  `wasm-gc` 档无平台熵源，请改用 `opaque_style_with_seed` / `opaque_style_with`。
- 随机流是 core 提供的 **ChaCha8（8 轮变体）**，本项目不宣称其等同 ChaCha20 强度。
- 不做注解式鉴权（语言无注解，这是语言事实不是待办）；不做 JWT——本库的令牌是**不透明随机串 +
  服务端会话**，需要 JWT 的项目请另找方案，别指望这里补上。框架中间件适配已交付 moonback 那一层
  （`mldong/moon-token-moonback`），其余框架照它的形状另写一层即可，库不动。
- 存储层不落 token 哈希（键位属共享内核，v1 未开放该钩子）。

## 许可与模块

Apache-2.0。同家族发布件：`mldong/moon-token`（本包）、`mldong/moon-token-store`（契约与内存适配器）、
`mldong/moon-token-store-file`（文件后端）、`mldong/moon-token-store-redis`（Redis 后端）、
`mldong/moon-token-moonback`（moonback 适配层）。各模块版本号独立、按拓扑序发布
（store 先，core / store-file / store-redis 随后，moonback 最后），具体代次以各目录
`moon.mod` 现读为准。

设计参考 [Sa-Token](https://github.com/dromara/Sa-Token)，许可证为
[Apache-2.0](https://github.com/dromara/Sa-Token/blob/dev/LICENSE)。参考范围是双向会话映射、
会话分层、并发登录、活跃时效与淘汰语义；本包的 MoonBit 领域模型与异步端口由本项目实现。
