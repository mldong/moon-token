///|
/// GR 系列：授权快照（P:）在会话终结时的作废语义，以及首请求竞态。
/// 公开保证是“会话终结快照随之作废、每窗口至多问业务一次”；
/// 这几条专门钉“会话被轮转/顶掉/注销/禁用时 P: 不得残留或回写”。

///|
struct GrantLifePerms {}

///|
pub impl @port.PermissionProvider for GrantLifePerms with fn get_permissions(
  _self,
  _login_id,
  _device,
  _extra,
) {
  ["p1"]
}

///|
pub impl @port.PermissionProvider for GrantLifePerms with fn get_roles(
  _self,
  _login_id,
  _device,
  _extra,
) {
  ["r1"]
}

///|
pub impl @port.PermissionProvider for GrantLifePerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  _extra,
) {
  false
}

///|
pub extend GrantLifePerms with @port.PermissionProvider::{
  get_permissions,
  get_roles,
  is_super_admin,
}

///|
async fn grant_sleep(ms : Int32) -> Unit noraise {
  if ms > 0 {
    @async.sleep(ms)
  }
}

///|
struct SlowGrantStore {
  inner : @mem.MemoryStore
  mut slow_prefix : String
  mut slow_ms : Int32
  mut started : Bool
}

///|
fn slow_grant_store(realm : String) -> SlowGrantStore {
  {
    inner: @mem.MemoryStore::new(realm),
    slow_prefix: "",
    slow_ms: 0,
    started: false,
  }
}

///|
pub impl @port.TokenStore for SlowGrantStore with fn get(self, key) {
  if !self.slow_prefix.is_empty() && key.has_prefix(self.slow_prefix) {
    self.started = true
    grant_sleep(self.slow_ms)
  }
  self.inner.get(key)
}

///|
pub impl @port.TokenStore for SlowGrantStore with fn set(
  self,
  key,
  payload,
  expire_at,
) {
  self.inner.set(key, payload, expire_at)
}

///|
pub impl @port.TokenStore for SlowGrantStore with fn del(self, keys) {
  self.inner.del(keys)
}

///|
pub impl @port.TokenStore for SlowGrantStore with fn get_and_del(self, key) {
  self.inner.get_and_del(key)
}

///|
pub impl @port.TokenStore for SlowGrantStore with fn apply(self, patch) {
  self.inner.apply(patch)
}

///|
pub impl @port.TokenStore for SlowGrantStore with fn sweep(self, now) {
  self.inner.sweep(now)
}

///|
pub impl @port.TokenStore for SlowGrantStore with fn get_many(self, keys) {
  self.inner.get_many(keys)
}

///|
pub impl @port.TokenStore for SlowGrantStore with fn list_sessions(
  self,
  filter,
  cursor,
  limit,
) {
  self.inner.list_sessions(filter, cursor, limit)
}

///|
pub extend SlowGrantStore with @port.TokenStore::{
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
fn grant_life_auth(
  realm : String,
  store : SlowGrantStore,
) -> @app.TokenAuth[SlowGrantStore, GrantLifePerms] {
  @app.TokenAuth::new(
    realm,
    @app.TokenConfig::default(),
    store,
    GrantLifePerms::{ },
    @style.opaque_style(),
  )
}

///|
async test "GR1 轮转后旧 access 的授权快照必须被清掉" {
  let store = @mem.MemoryStore::new("gr1")
  let auth = @app.TokenAuth::new(
    "gr1",
    @app.TokenConfig::default(),
    store,
    GrantLifePerms::{ },
    @style.opaque_style(),
  )
  let keys = @port.KeySpace::of("gr1")
  let first = auth.login("u1", device="pc")
  let _ = auth.authenticate(first.token)
  let old_key = keys.grants(first.token)
  assert_true(store.get(old_key) is Some(_))
  let next = auth.rotate(first.refresh_token)
  assert_eq(store.get(old_key), None)
  assert_eq(auth.check_login(next.token), "u1")
}

///|
async test "GR2 Supersede 顶人后旧令牌的授权快照必须被清掉" {
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Supersede
  let store = @mem.MemoryStore::new("gr2")
  let auth = @app.TokenAuth::new(
    "gr2",
    cfg,
    store,
    GrantLifePerms::{ },
    @style.opaque_style(),
  )
  let keys = @port.KeySpace::of("gr2")
  let first = auth.login("u1", device="pc")
  let _ = auth.authenticate(first.token)
  let old_key = keys.grants(first.token)
  assert_true(store.get(old_key) is Some(_))
  let second = auth.login("u1", device="pad")
  assert_eq(store.get(old_key), None)
  assert_eq(auth.check_login(second.token), "u1")
}

///|
async test "GR3 首次鉴权在途时注销：结束后授权快照不得回写" {
  let store = slow_grant_store("gr3")
  let auth = grant_life_auth("gr3", store)
  let keys = @port.KeySpace::of("gr3")
  let login = auth.login("u1", device="pc")
  let grant_key = keys.grants(login.token)
  store.slow_prefix = grant_key
  store.slow_ms = 80
  store.started = false
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    group.spawn_bg() <| () => {
      try auth.authenticate(login.token) |> ignore catch {
        err => errors.push(err.message())
      }
    }
    group.spawn_bg() <| () => {
      while !store.started {
        @async.sleep(1)
      }
      auth.logout(login.token) catch {
        err => errors.push(err.message())
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(store.inner.get(grant_key), None)
}

///|
async test "GR4 首次鉴权在途时禁用：结束后授权快照不得回写" {
  let store = slow_grant_store("gr4")
  let auth = grant_life_auth("gr4", store)
  let keys = @port.KeySpace::of("gr4")
  let login = auth.login("u1", device="pc")
  let grant_key = keys.grants(login.token)
  store.slow_prefix = grant_key
  store.slow_ms = 80
  store.started = false
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    group.spawn_bg() <| () => {
      try auth.authenticate(login.token) |> ignore catch {
        err => errors.push(err.message())
      }
    }
    group.spawn_bg() <| () => {
      while !store.started {
        @async.sleep(1)
      }
      auth.disable("u1", @port.Duration::from_hours(1L)) catch {
        err => errors.push(err.message())
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(store.inner.get(grant_key), None)
}
