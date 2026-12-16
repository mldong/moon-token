///|
/// INT1：真文件后端 + 应用层并发。
/// C 系列用故意让出的 YieldStore 放大交错点，FS 系列只测存储端口；
/// 这一条把两者接起来：FileStore 上跑并发 Shared 登录、并发权限取数、
/// 并发轮转，并在每一步之间重开实例确认落盘一致。

///|
struct IntProbe {
  mut calls : Int
  mut perms : Array[String]
  mut roles : Array[String]
}

///|
let int_probe : IntProbe = { calls: 0, perms: [], roles: [] }

///|
struct IntPerms {}

///|
pub impl @port.PermissionProvider for IntPerms with fn get_permissions(
  _self,
  _login_id,
  _device,
  _extra,
) {
  int_probe.calls += 1
  @async.sleep(15)
  int_probe.perms
}

///|
pub impl @port.PermissionProvider for IntPerms with fn get_roles(
  _self,
  _login_id,
  _device,
  _extra,
) {
  int_probe.calls += 1
  int_probe.roles
}

///|
pub impl @port.PermissionProvider for IntPerms with fn is_super_admin(
  _self,
  _login_id,
  _device,
  _extra,
) {
  int_probe.calls += 1
  false
}

///|
pub extend IntPerms with @port.PermissionProvider::{
  get_permissions,
  get_roles,
  is_super_admin,
}

///|
fn int_auth(
  store : @file.FileStore,
) -> @app.TokenAuth[@file.FileStore, IntPerms] {
  let cfg = @app.TokenConfig::default()
  cfg.concurrent = @port.Shared
  @app.TokenAuth::new(
    "int-file",
    cfg,
    store,
    IntPerms:: {},
    @style.opaque_style(),
  )
}

///|
async test "INT1 FileStore 后端应用层并发：Shared 合并、权限一轮、轮转单胜、重开认回" {
  let dir = @fs.tmpdir(prefix="mt-int1.")
  defer @fs.rmdir(dir, recursive=true)
  int_probe.calls = 0
  int_probe.perms = ["user:info"]
  int_probe.roles = ["user"]
  let store1 = @file.FileStore::open("int-file", dir)
  let auth1 = int_auth(store1)
  let outcomes : Array[@app.LoginResult] = []
  let errors : Array[String] = []
  @async.with_task_group() <| group => {
    for _ in 0..<8 {
      group.spawn_bg() <| () => {
        try {
          outcomes.push(auth1.login("u1", device="pc"))
        } catch {
          err => errors.push(err.message())
        }
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(outcomes.length(), 8)
  let token = outcomes[0].token
  let refresh_token = outcomes[0].refresh_token
  let mut fresh = 0
  for r in outcomes {
    assert_eq(r.token, token)
    if !r.reused {
      fresh += 1
    }
  }
  assert_eq(fresh, 1)
  assert_eq(int_probe.calls, 0)
  // 并发首请求权限：真文件后端下仍只问供数端口一轮
  let perm_ok : Array[Bool] = []
  @async.with_task_group() <| group => {
    for _ in 0..<8 {
      group.spawn_bg() <| () => {
        try {
          perm_ok.push(auth1.has_permission(token, ["user:info"]))
        } catch {
          err => errors.push(err.message())
        }
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(perm_ok.length(), 8)
  for ok in perm_ok {
    assert_true(ok)
  }
  assert_eq(int_probe.calls, 3)
  // 重开实例：会话与授权快照都已落盘，不再问业务
  let store2 = @file.FileStore::open("int-file", dir)
  let auth2 = int_auth(store2)
  assert_eq(auth2.check_login(token), "u1")
  assert_true(auth2.has_permission(token, ["user:info"]))
  assert_eq(int_probe.calls, 3)
  // 并发轮转同一枚 refresh：只一路胜出
  let fresh_pairs : Array[@app.LoginResult] = []
  let fail_codes : Array[Int] = []
  @async.with_task_group() <| group => {
    for _ in 0..<8 {
      group.spawn_bg() <| () => {
        try {
          fresh_pairs.push(auth2.rotate(refresh_token))
        } catch {
          err => match err {
            @port.NotLogin(reason) => fail_codes.push(reason.code())
            _ => errors.push(err.message())
          }
        }
      }
    }
  }
  assert_eq(errors, [])
  assert_eq(fresh_pairs.length(), 1)
  assert_eq(fail_codes.length(), 7)
  for code in fail_codes {
    assert_eq(code, @port.RefreshInvalid.code())
  }
  let next = fresh_pairs[0]
  // 再重开：旧对失效、新对有效
  let store3 = @file.FileStore::open("int-file", dir)
  let auth3 = int_auth(store3)
  assert_eq(auth3.is_login(token), false)
  assert_eq(auth3.check_login(next.token), "u1")
}
