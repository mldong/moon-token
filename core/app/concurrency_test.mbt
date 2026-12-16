///|
/// C 系列：应用层并发不变量（配一个每个操作都主动让出的 TokenStore，
/// 把 Redis/文件后端真实存在的 await 交错点放大出来）。
/// 与 A59 一样，本组用例会挂起；因此不碰全局假时钟/共享探针，只用真时钟与独立 realm。

///|
pub(all) struct YieldStore {
  inner : @mem.MemoryStore
  yield_ms : Int
  mut slow_set_prefix : String
  mut slow_set_ms : Int
  mut slow_set_started : Bool
}

///|
fn yield_store(realm : String) -> YieldStore {
  YieldStore::{
    inner: @mem.MemoryStore::new(realm),
    yield_ms: 1,
    slow_set_prefix: "",
    slow_set_ms: 0,
    slow_set_started: false,
  }
}

///|
async fn yield_point(ms : Int) -> Unit noraise {
  if ms > 0 {
    @async.sleep(ms)
  }
}

///|
/// 等慢写钩子真正开始（带上限，避免别的用例弄坏前置条件时整个套件挂死）。
async fn wait_slow_started(store : YieldStore) -> Bool {
  for _ in 0..<1000 {
    if store.slow_set_started {
      return true
    }
    @async.sleep(1)
  }
  false
}

///|
pub impl @port.TokenStore for YieldStore with fn get(self, key) {
  yield_point(self.yield_ms)
  self.inner.get(key)
}

///|
pub impl @port.TokenStore for YieldStore with fn set(
  self,
  key,
  payload,
  expire_at,
) {
  if !self.slow_set_prefix.is_empty() &&
    key.has_prefix(self.slow_set_prefix) {
    self.slow_set_started = true
    yield_point(self.slow_set_ms)
  } else {
    yield_point(self.yield_ms)
  }
  self.inner.set(key, payload, expire_at)
  yield_point(self.yield_ms)
}

///|
pub impl @port.TokenStore for YieldStore with fn del(self, keys) {
  yield_point(self.yield_ms)
  self.inner.del(keys)
  yield_point(self.yield_ms)
}

///|
pub impl @port.TokenStore for YieldStore with fn get_and_del(self, key) {
  yield_point(self.yield_ms)
  let value = self.inner.get_and_del(key)
  yield_point(self.yield_ms)
  value
}

///|
pub impl @port.TokenStore for YieldStore with fn apply(self, patch) {
  yield_point(self.yield_ms)
  self.inner.apply(patch)
  yield_point(self.yield_ms)
}

///|
pub impl @port.TokenStore for YieldStore with fn sweep(self, now) {
  yield_point(self.yield_ms)
  let n = self.inner.sweep(now)
  yield_point(self.yield_ms)
  n
}

///|
pub impl @port.TokenStore for YieldStore with fn get_many(self, keys) {
  yield_point(self.yield_ms)
  let out = self.inner.get_many(keys)
  yield_point(self.yield_ms)
  out
}

///|
pub impl @port.TokenStore for YieldStore with fn list_sessions(
  self,
  filter,
  cursor,
  limit,
) {
  yield_point(self.yield_ms)
  let page = self.inner.list_sessions(filter, cursor, limit)
  yield_point(self.yield_ms)
  page
}

///|
pub extend YieldStore with @port.TokenStore::{
  get,
  set,
  del,
  get_and_del,
  apply,
  sweep,
  get_many,
  list_sessions,
}

///|
struct NoPerms {}

///|
pub impl @port.PermissionProvider for NoPerms with fn get_permissions(
  _self,
  _login_id,
  _device,
  _extra,
) {
  []
}

///|
pub impl @port.PermissionProvider for NoPerms with fn get_roles(
  _self,
  _login_id,
  _device,
  _extra,
) {
  []
}

///|
pub impl @port.PermissionProvider for NoPerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  _extra,
) {
  false
}

///|
pub extend NoPerms with @port.PermissionProvider::{
  get_permissions,
  get_roles,
  is_super_admin,
}

///|
fn concurrent_auth(
  realm : String,
  config : @app.TokenConfig,
  store : YieldStore,
) -> @app.TokenAuth[YieldStore, NoPerms] {
  @app.TokenAuth::new(
    realm,
    config,
    store,
    NoPerms:: {},
    @style.opaque_style(),
  )
}

///|
struct LoginOutcome {
  results : Array[@app.LoginResult]
  errors : Array[String]
}

///|
async fn run_concurrent_logins(
  auth : @app.TokenAuth[YieldStore, NoPerms],
  login_id : String,
  n : Int,
  same_device : Bool,
) -> LoginOutcome {
  let outcome : LoginOutcome = { results: [], errors: [] }
  @async.with_task_group() <| group => {
    for i in 0..<n {
      let device = if same_device { "pc" } else { "d\{i}" }
      group.spawn_bg() <| () => {
        try {
          outcome.results.push(auth.login(login_id, device=device))
        } catch {
          err => outcome.errors.push(err.message())
        }
      }
    }
  }
  outcome
}

///|
fn not_login_code_of(err : @port.TokenError) -> Int {
  match err {
    @port.NotLogin(reason) => reason.code()
    _ => -1
  }
}

///|
async fn access_failure_code(
  auth : @app.TokenAuth[YieldStore, NoPerms],
  token : String,
) -> Int {
  try {
    auth.check_login(token) |> ignore
    -1
  } catch {
    err => not_login_code_of(err)
  }
}

///|
async test "C1 并发 Coexist 登录：同账号 8 设备会话与反查族全部保留" {
  let store = yield_store("conc-coexist")
  let auth = concurrent_auth("conc-coexist", @app.TokenConfig::default(), store)
  let outcome = run_concurrent_logins(auth, "u1", 8, false)
  assert_eq(outcome.errors, [])
  assert_eq(outcome.results.length(), 8)
  let list = auth.get_token_list_by_login_id("u1")
  assert_eq(list.length(), 8)
  for r in outcome.results {
    assert_eq(auth.check_login(r.token), "u1")
  }
}

///|
async test "C2 并发 Shared 首次登录同设备：应共用同一枚令牌" {
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Shared
  let store = yield_store("conc-shared")
  let auth = concurrent_auth("conc-shared", cfg, store)
  let outcome = run_concurrent_logins(auth, "u1", 8, true)
  assert_eq(outcome.errors, [])
  assert_eq(outcome.results.length(), 8)
  let first = outcome.results[0].token
  let mut fresh = 0
  for r in outcome.results {
    assert_eq(r.token, first)
    if !r.reused {
      fresh += 1
    }
  }
  assert_eq(fresh, 1)
  assert_eq(auth.get_token_list_by_login_id("u1").length(), 1)
}

///|
async test "C3 并发 Supersede 登录：最终只留一枚有效会话，其余精确报被顶" {
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Supersede
  let store = yield_store("conc-supersede")
  let auth = concurrent_auth("conc-supersede", cfg, store)
  let outcome = run_concurrent_logins(auth, "u1", 8, false)
  assert_eq(outcome.errors, [])
  assert_eq(outcome.results.length(), 8)
  let active = auth.get_token_list_by_login_id("u1")
  assert_eq(active.length(), 1)
  let winner = active[0].token
  let mut winners = 0
  let mut superseded = 0
  for r in outcome.results {
    if r.token == winner {
      winners += 1
      assert_eq(auth.check_login(r.token), "u1")
    } else {
      assert_eq(
        access_failure_code(auth, r.token),
        @port.SupersededByLogin.code(),
      )
      superseded += 1
    }
  }
  assert_eq(winners, 1)
  assert_eq(superseded, 7)
}

///|
async test "C4 并发登录撞 max_sessions：最终活会话不超过上限且淘汰可精确反馈" {
  let cfg = @app.TokenConfig::default()
  cfg.max_sessions = 3
  let store = yield_store("conc-cap")
  let auth = concurrent_auth("conc-cap", cfg, store)
  let outcome = run_concurrent_logins(auth, "u1", 8, false)
  assert_eq(outcome.errors, [])
  assert_eq(outcome.results.length(), 8)
  let active = auth.get_token_list_by_login_id("u1")
  assert_eq(active.length(), 3)
  let mut alive = 0
  let mut gone = 0
  for r in outcome.results {
    let token = r.token
    if active.any(info => info.token == token) {
      alive += 1
      assert_eq(auth.check_login(token), "u1")
    } else {
      gone += 1
      assert_eq(access_failure_code(auth, token), @port.UnknownToken.code())
    }
  }
  assert_eq(alive, 3)
  assert_eq(gone, 5)
}

///|
async test "C5 并发注销同一枚令牌：幂等且只发一次 LoggedOut 事件" {
  let store = yield_store("conc-logout")
  let auth = concurrent_auth("conc-logout", @app.TokenConfig::default(), store)
  let t = auth.login("u1", device="pc").token
  let seen : Array[Int] = []
  auth.on_event(ev => seen.push(ev.event_type.code()))
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    for _ in 0..<8 {
      group.spawn_bg() <| () => {
        try {
          auth.logout(t)
        } catch {
          err => errors.push(err.message())
        }
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(seen.filter(code => code == @event.LoggedOut.code()).length(), 1)
  assert_eq(access_failure_code(auth, t), @port.UnknownToken.code())
}

///|
async test "C6 并发按枚踢同一枚令牌：只有一路成功且只发一次 Kicked 事件" {
  let store = yield_store("conc-kickone")
  let auth = concurrent_auth("conc-kickone", @app.TokenConfig::default(), store)
  let t = auth.login("u1", device="pad").token
  let seen : Array[Int] = []
  auth.on_event(ev => seen.push(ev.event_type.code()))
  let hits : Array[Int] = []
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    for _ in 0..<8 {
      group.spawn_bg() <| () => {
        try {
          hits.push(auth.kickout_token(t))
        } catch {
          err => errors.push(err.message())
        }
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(hits.length(), 8)
  assert_eq(hits.filter(n => n == 1).length(), 1)
  assert_eq(seen.filter(code => code == @event.Kicked.code()).length(), 1)
  assert_eq(access_failure_code(auth, t), @port.KickedOut.code())
}

///|
/// 确定性交错：让 check_login 的续期写盘停在慢钩子里，此时另一路注销；
/// 无令牌闸时注销先删、续期后写会把已注销会话复活，这里钉住最终必须仍是注销态。
async test "C7 续期与注销并发：令牌闸保证注销后不被续期写回复活" {
  // IdleMark + 0 节流窗：无论全局时钟槽被同批其它用例短暂改成什么值，
  // 正常会话都会走 Mark(now) 触发那次 T: 写回，不依赖"两次读钟有差"。
  let cfg = @app.TokenConfig::default()
  cfg.renewal = @port.IdleMark
  cfg.active_timeout = @port.Duration::from_hours(1L)
  cfg.renew_min_interval = @port.Duration::from_millis(0L)
  let store = yield_store("conc-revive")
  let auth = concurrent_auth("conc-revive", cfg, store)
  let t = auth.login("u1", device="pc").token
  store.slow_set_prefix = @port.KeySpace::of("conc-revive").token(t)
  store.slow_set_ms = 40
  store.slow_set_started = false
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    group.spawn_bg() <| () => {
      try {
        auth.check_login(t) |> ignore
      } catch {
        err => errors.push("check: " + err.message())
      }
    }
    group.spawn_bg() <| () => {
      if !wait_slow_started(store) {
        errors.push("logout: slow set never started")
      } else {
        try {
          auth.logout(t)
        } catch {
          err => errors.push("logout: " + err.message())
        }
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(access_failure_code(auth, t), @port.UnknownToken.code())
}

///|
async test "C8 并发轮转同一枚 refresh：只成功一路，其余 RefreshInvalid，新对可用" {
  let store = yield_store("conc-rotate")
  let auth = concurrent_auth("conc-rotate", @app.TokenConfig::default(), store)
  let login = auth.login("u1", device="pc")
  let fresh : Array[@app.LoginResult] = []
  let fail_codes : Array[Int] = []
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    for _ in 0..<8 {
      group.spawn_bg() <| () => {
        try {
          fresh.push(auth.rotate(login.refresh_token))
        } catch {
          err => {
            let code = not_login_code_of(err)
            if code < 0 {
              errors.push(err.message())
            } else {
              fail_codes.push(code)
            }
          }
        }
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(fresh.length(), 1)
  assert_eq(fail_codes.length(), 7)
  for code in fail_codes {
    assert_eq(code, @port.RefreshInvalid.code())
  }
  assert_eq(access_failure_code(auth, login.token), @port.UnknownToken.code())
  let next = fresh[0]
  assert_eq(auth.check_login(next.token), "u1")
  assert_eq(auth.get_token_list_by_login_id("u1").length(), 1)
}

///|
async test "C9 并发更新账号会话的两个属性：不丢更新" {
  let store = yield_store("conc-acct")
  let auth = concurrent_auth("conc-acct", @app.TokenConfig::default(), store)
  auth.login("u1", device="pc") |> ignore
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    group.spawn_bg() <| () => {
      try {
        auth.update_account_session("u1", "k0", Some("v0"))
      } catch {
        err => errors.push(err.message())
      }
    }
    group.spawn_bg() <| () => {
      try {
        auth.update_account_session("u1", "k1", Some("v1"))
      } catch {
        err => errors.push(err.message())
      }
    }
  }
  assert_eq(errors, [])
  match auth.get_account_session("u1") {
    None => fail("账号会话应已建立")
    Some(record) => {
      assert_eq(record.attrs.get("k0"), Some("v0"))
      assert_eq(record.attrs.get("k1"), Some("v1"))
    }
  }
}

///|
struct RacePerms {}

///|
struct RaceProbe {
  mut calls : Int
  mut perms : Array[String]
}

///|
let race_probe : RaceProbe = { calls: 0, perms: [] }

///|
pub impl @port.PermissionProvider for RacePerms with fn get_permissions(
  _self,
  _login_id,
  _device,
  _extra,
) {
  race_probe.calls += 1
  @async.sleep(20)
  race_probe.perms
}

///|
pub impl @port.PermissionProvider for RacePerms with fn get_roles(
  _self,
  _login_id,
  _device,
  _extra,
) {
  race_probe.calls += 1
  []
}

///|
pub impl @port.PermissionProvider for RacePerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  _extra,
) {
  race_probe.calls += 1
  false
}

///|
pub extend RacePerms with @port.PermissionProvider::{
  get_permissions,
  get_roles,
  is_super_admin,
}

///|
async test "C10 授权取数在途时作废：等取数完成后再清，下一次请求必须重取" {
  race_probe.calls = 0
  race_probe.perms = ["p1"]
  let store = @mem.MemoryStore::new("conc-grant")
  let auth = @app.TokenAuth::new(
    "conc-grant",
    @app.TokenConfig::default(),
    store,
    RacePerms:: {},
    @style.opaque_style(),
  )
  let t = auth.login("u1", device="pc").token
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    group.spawn_bg() <| () => {
      try {
        auth.authenticate(t) |> ignore
      } catch {
        err => errors.push("auth: " + err.message())
      }
    }
    group.spawn_bg() <| () => {
      while race_probe.calls == 0 {
        @async.sleep(1)
      }
      try {
        auth.invalidate_grants("u1") |> ignore
      } catch {
        err => errors.push("invalidate: " + err.message())
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(race_probe.calls, 3)
  // 缓存已被清掉：换权限后下一次必须重问一轮，读到的也是新值
  race_probe.perms = ["p2"]
  assert_true(auth.has_permission(t, ["p2"]))
  assert_eq(race_probe.calls, 6)
}

///|
async test "C11 续期与按账号踢并发：踢出后令牌必须立即报 KickedOut" {
  let cfg = @app.TokenConfig::default()
  cfg.renewal = @port.IdleMark
  cfg.active_timeout = @port.Duration::from_hours(1L)
  cfg.renew_min_interval = @port.Duration::from_millis(0L)
  let store = yield_store("conc-kickrace")
  let auth = concurrent_auth("conc-kickrace", cfg, store)
  let t = auth.login("u1", device="pc").token
  store.slow_set_prefix = @port.KeySpace::of("conc-kickrace").token(t)
  store.slow_set_ms = 40
  store.slow_set_started = false
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    group.spawn_bg() <| () => {
      try {
        auth.check_login(t) |> ignore
      } catch {
        err => errors.push("check: " + err.message())
      }
    }
    group.spawn_bg() <| () => {
      if !wait_slow_started(store) {
        errors.push("kickout: slow set never started")
      } else {
        try {
          auth.kickout("u1", device="pc") |> ignore
        } catch {
          err => errors.push("kickout: " + err.message())
        }
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(access_failure_code(auth, t), @port.KickedOut.code())
}

///|
async test "C12 更新令牌属性与注销并发：注销后属性写不回来" {
  let store = yield_store("conc-attrdel")
  let auth = concurrent_auth("conc-attrdel", @app.TokenConfig::default(), store)
  let t = auth.login("u1", device="pc").token
  store.slow_set_prefix = @port.KeySpace::of("conc-attrdel").token(t)
  store.slow_set_ms = 40
  store.slow_set_started = false
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    group.spawn_bg() <| () => {
      try {
        auth.update_token_session(t, "k", Some("v"))
      } catch {
        err => errors.push("update: " + err.message())
      }
    }
    group.spawn_bg() <| () => {
      if !wait_slow_started(store) {
        errors.push("logout: slow set never started")
      } else {
        try {
          auth.logout(t)
        } catch {
          err => errors.push("logout: " + err.message())
        }
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(access_failure_code(auth, t), @port.UnknownToken.code())
}

///|
async test "C13 轮转与按账号注销并发：最终不留下仍然可用的会话" {
  let store = yield_store("conc-rotlogout")
  let auth = concurrent_auth("conc-rotlogout", @app.TokenConfig::default(), store)
  let login = auth.login("u1", device="pc")
  let rotated : Array[@app.LoginResult] = []
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    group.spawn_bg() <| () => {
      try {
        rotated.push(auth.rotate(login.refresh_token))
      } catch {
        err =>
          if not_login_code_of(err) != @port.RefreshInvalid.code() {
            errors.push(err.message())
          }
      }
    }
    group.spawn_bg() <| () => {
      try {
        auth.logout_by_id("u1") |> ignore
      } catch {
        err => errors.push(err.message())
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(auth.get_token_list_by_login_id("u1").length(), 0)
  assert_eq(access_failure_code(auth, login.token), @port.UnknownToken.code())
  if rotated.length() > 0 {
    assert_eq(
      access_failure_code(auth, rotated[0].token),
      @port.UnknownToken.code(),
    )
  }
}
