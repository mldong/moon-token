///|
/// Redis 适配器：moon-token 的第二个真后端（`store-file` 之后）。
/// 存在的理由是**多实例共享会话**——内存版与文件版都只服务单进程。
///
/// 物理映射（键位与线格式一律取自共享内核，适配器不发明字段名）：
/// - `{realm}:T:{token}` → STRING，`PXAT` 到传入的 `expire_at`
/// - `{realm}:A:{login_id}` → STRING（整条 `FamilyRecord` 线格式），**改族必须 CAS**
/// - `{realm}:Z` → ZSET，member=token、score=登录时刻，是 `list_sessions` 的枚举源
/// - `{realm}:S:` / `R:` / `D:` / `P:` → 普通 STRING，走同一套 `set`/`get`/`del`
///
/// 三条与参考实现（`store/memory`）对齐的硬口径，都在测试里钉着：
/// ① 惰性过期分两档——`T:` 键的 TTL 已经是 `expire_at + kick_grace`（加窗收在
///    `TokenConfig::key_expire_at`，core 传给 store 的就是加过窗的值），
///    所以适配器**绝不再加一次**；"过了签发时效但还在保留窗内"照旧返回载荷，
///    让裁决层能报 `SessionExpired` 而不是塌成 `UnknownToken`。
/// ② `apply` 的每个变体都幂等，`ForgetTokens` 与 `RemoveTokens` 的差别只在留不留 `T:` 键，
///    `RefreshLogin` 移回队尾刷 `lt` 但不推版本号。
/// ③ `list_sessions` 的序与游标和内存版逐字同尺（登录时刻新在前，同刻按 token 倒排）。
pub(all) struct RedisStore {
  client : @redis_client.RedisClient
  keys : @port.KeySpace
}

///|
/// 族键的乐观并发：整块比对再写。`ARGV[1]='0'` 表示"预期这键还不存在"，
/// `'1'` 表示"预期它等于 `ARGV[2]`"；不匹配就返回 -1，由调用方重读重试。
/// 比对整块载荷而不是比对 `ver` 字段：载荷是转义过的线格式，比对字节最没有歧义。
let family_cas_script : String = "local cur = redis.call('GET', KEYS[1]) if ARGV[1] == '0' then if cur then return -1 end else if cur ~= ARGV[2] then return -1 end end redis.call('SET', KEYS[1], ARGV[3]) if ARGV[4] ~= '0' then redis.call('PEXPIREAT', KEYS[1], ARGV[4]) end return 1"

///|
/// 原子取删。低版本 Redis（我们部署的 5.0.4）没有 `GETDEL`（6.2+ 才有），
/// 所以两台都走同一条 Lua——判据不能依赖服务端版本。
let get_and_del_script : String = "local v = redis.call('GET', KEYS[1]) if v then redis.call('DEL', KEYS[1]) end return v"

///|
/// 族 CAS 的最大重试次数。并发登录在同账号上是"几台设备各写一次"，个位数足够；
/// 超出就投端口错误，绝不静默整块覆盖（那会丢别的设备刚写的成员）。
let cas_retries : Int = 8

///|
/// MGET 的分块大小：在线列表一次可能取回几百个 token，一帧发出去会让服务端
/// 与客户端都吃一次超大请求。
let mget_chunk : Int = 200

///|
/// 连接参数。`open` 返回之后不再持有它们，但「错位即重建」要用，所以跟着闸一起存一份。
priv struct Spec {
  host : String
  port : Int
  password : String
  db : Int
}

///|
/// 一条连接的运行时状态：串行闸、当前连接、重建参数。
priv struct Link {
  /// `open` 建立的那条连接，同时是本实例在闸表里的**身份键**。
  /// 重建只换 `live`，身份键不跟着换——换了就等于换了一条连接。
  origin : @redis_client.RedisClient
  /// 「写命令 + 读应答」整段的串行闸
  mu : @async.Mutex
  /// 当前连接：错位重建之后指向新连接
  mut live : @redis_client.RedisClient
  /// 重建参数。不是 `open` 造出来的实例（两个字段都是公开的，外面能自己拼一个）
  /// 没有这一段，那一档重建会如实上抛而不是假装恢复。
  spec : Spec?
  /// `close()` 之后置真。在途请求醒来时看见它就不许再把连接重建回来——那条新连接
  /// 已经不在闸表里，没人会再关它；同一实例后续的 `ask` 也用这一档直接拒掉。
  mut closed : Bool
}

///|
/// 闸表的容器。这一版语言不支持模块级 `let mut`，可变集合只能挂在不可变绑定的
/// 可变字段上。
priv struct Links {
  rows : Array[Link]
}

///|
/// 包级闸表：一条连接一行，按 `client` 的**物理身份**查。
///
/// 为什么不放进 `RedisStore` 的字段里：那个结构体是 `pub(all)` 的，多一个字段
/// （哪怕 `priv`）接口文件 pkg.generated.mbti 就会多出 `// private fields` 一行，而这次
/// 改动的硬约束是「公开面逐字不变」（`ask()` 签名与 mbti 都不动）。单线程协作调度下
/// 这张表的「查—插」之间没有挂起点，不会自己和自己抢。
///
/// **身份判据的前提**：`physical_equal(origin, client)` 成立，靠的是 MoonBit 的 struct 值
/// 是共享引用——同一份值的多份绑定物理相等，`open` 里 push 的 `origin` 与返回给调用方的
/// `client` 是同一份。这条语义要是变了（比如将来 struct 改成按值复制），闸会静默失效，
/// 但 RS9/RS10 会立刻红（并发串帧 ⇒ 回读不等值 / 进程 abort），不靠注释兜着。
/// 表不随「开—关」变瘦：关掉的行走 `closed` 档，进程内 store 实例本来就是个位数。
let links : Links = { rows: [] }

///|
/// 按参数建一条连接。`AUTH`/`SELECT` 由 `@redis_client.connect` 自己发，失败它会先
/// 关连接再抛。`password` 空串＝不发 `AUTH`（发了会被无鉴权的服务端当成错误），
/// `db` 0 也照发 `SELECT`，与内存版「realm 决定隔离」的口径一致。
async fn dial(spec : Spec) -> @redis_client.RedisClient raise @port.TokenError {
  let client = try {
    if spec.password.is_empty() {
      Ok(@redis_client.connect(spec.host, port=spec.port, db=spec.db))
    } else {
      Ok(
        @redis_client.connect(
          spec.host,
          port=spec.port,
          password=spec.password,
          db=spec.db,
        ),
      )
    }
  } catch {
    @redis_client.ConnectError::AuthFailed(msg) => Err(msg)
    @redis_client.ConnectError::SelectFailed(msg) => Err(msg)
    _ => Err("socket setup failed")
  }
  match client {
    Ok(c) => c
    Err(msg) =>
      raise @port.Store(
        "redis connect to \{spec.host}:\{spec.port.to_string()} failed: \{msg}",
      )
  }
}

///|
/// 建立连接。
pub async fn RedisStore::open(
  realm : String,
  host : String,
  port? : Int = 6379,
  password? : String = "",
  db? : Int = 0,
) -> RedisStore raise @port.TokenError {
  let spec : Spec = { host, port, password, db }
  let client = dial(spec)
  // 连接建立期间外部拿不到这个实例（`AUTH`/`SELECT` 都在 `connect` 里跑完才返回），
  // 所以登记闸这一步不用再自己护一次。
  links.rows.push({
    origin: client,
    mu: @async.Mutex(),
    live: client,
    spec: Some(spec),
    closed: false,
  })
  { client, keys: @port.KeySpace::of(realm), }
}

///|
/// 查本实例那一行闸，**不创建**。`link()` 与 `close()` 共用这一个判据。
fn RedisStore::find_link(self : RedisStore) -> Link? {
  for row in links.rows {
    if physical_equal(row.origin, self.client) {
      return Some(row)
    }
  }
  None
}

///|
/// 取本实例那一行闸；外面自己拼的实例（没有登记过）就地补一行，闸照样生效。
fn RedisStore::link(self : RedisStore) -> Link {
  match self.find_link() {
    Some(row) => row
    None => {
      let row : Link = {
        origin: self.client,
        mu: @async.Mutex(),
        live: self.client,
        spec: None,
        closed: false,
      }
      links.rows.push(row)
      row
    }
  }
}

///|
/// 关闭。签名保持同步不变，但**先在闸表里置 `closed` 再关 fd**：
/// - 在途请求醒来拿到的是 `store is closed`，不会去 `dial` 一条没人再关的新连接；
/// - 之后任何 `ask` 也在同一档被拒，不会拿一条已关的连接继续发命令；
/// - 重复 `close()` 是幂等空操作（测试到处 `defer store.close()`）。
///
/// 不等闸是有意的：`close()` 常出现在进程退出路径上，等一条卡住的请求会把退出拖死；
/// 代价是那一刻的在途请求以 `store error` 结束——正是要的形状，不是静默续命。
pub fn RedisStore::close(self : RedisStore) -> Unit {
  match self.find_link() {
    Some(row) =>
      if row.closed {
        ()
      } else {
        row.closed = true
        row.live.close()
      }
    None => self.client.close()
  }
}

///|
/// 连接层失败：写不出去、读帧中途断流、或读到的东西解不成 RESP 帧。
/// **只有这一档**允许「关连接＋重建＋重放」；服务端自己回的 `-ERR …` 是正常应答，
/// 连接没坏，不能拿重建去掩盖它。
priv suberror LinkLost {
  LinkLost(String)
}

///|
/// oboard/redis **0.2.3** 读帧器的失败词汇（该版本在 `moon.mod` 里钉死）。
/// 这些消息只可能由**读帧**产生：服务端的应答永远是 `ERR …` / `WRONGTYPE …` 那一路。
/// 认不出来的按「服务端应答」处理——宁可少重建一次，也不把真的 `-ERR` 吞成重建。
///
/// ⚠ 升 `oboard/redis` 时先过这条：0.3.0 已经改了文案（`Invalid bulk length` 无冒号、
/// 类型名 `RedisClient`→`Client`）。词表对不上就会静默漏判，把帧错当成服务端应答。
fn framing_fault(msg : String) -> Bool {
  let markers : Array[String] = [
    "Connection closed",
    "Empty response",
    "Unknown response type",
    "Invalid integer: ",
    "Invalid bulk length: ",
    "Invalid array count: ",
  ]
  markers.any(marker => msg.has_prefix(marker))
}

///|
/// 读帧失败可能藏在数组元素里：`read_array` 把每个元素的 `read_value()` 结果直接 push，
/// 元素坏掉时顶层拿到的是 `Array([… Error("Connection closed") …])` 而不是 `Error`。
/// 只认顶层 `Error` 会把这一档漏成「值缺失」（`text_of(Error) => None`），与这次要消灭的
/// `UnknownToken` 假象同形，所以这里递归扫一遍。返回第一处帧错文案，没有就 `None`。
fn framing_error_of(reply : @redis_client.RedisValue) -> String? {
  match reply {
    @redis_client.RedisValue::Error(msg) =>
      if framing_fault(msg) {
        Some(msg)
      } else {
        None
      }
    @redis_client.RedisValue::Array(items) => {
      for item in items {
        match framing_error_of(item) {
          Some(msg) => return Some(msg)
          None => ()
        }
      }
      None
    }
    _ => None
  }
}

///|
/// 连接层失败之后，这条命令能不能原样重放一次。
///
/// **白名单**，不是黑名单：新加命令时被迫在这里想一下它幂不幂等，而不是静默获得重放权。
/// 重试只在「读帧出错」这一档发生，且只发生一次。
///
/// 允许：`GET`/`MGET`/`SCAN`/`PING` 这类读、`SET`/`DEL`/`PEXPIREAT` 这类幂等写、
/// `ZADD`/`ZREM`/`ZRANGE` 这类集合操作，以及族 CAS 那条 `EVAL`——脚本先比对旧值再写，
/// 重放等价于「再来一次 CAS」，最坏是白跑一轮。
///
/// 不允许：`get_and_del` 那条 `EVAL`。它取完就删，若服务端已经执行而应答丢了，
/// 重放只能读到 nil——那正好把「连接坏了」伪装成「令牌不存在」，和这次要消灭的
/// `UnknownToken` 假象一模一样。这一条直接上抛，让调用方看见真实的 store 错误。
fn replayable(args : Array[String]) -> Bool {
  if args.length() == 0 {
    return false
  }
  match args[0] {
    "GET" | "MGET" | "SCAN" | "PING" => true
    "SET" | "DEL" | "PEXPIREAT" | "ZADD" | "ZREM" | "ZRANGE" => true
    "EVAL" => args.length() >= 2 && args[1] != get_and_del_script
    _ => false
  }
}

///|
/// 发一条命令并读完它的应答。**调用方必须已持有这条连接的闸。**
async fn ask_once(
  link : Link,
  args : Array[String],
) -> @redis_client.RedisValue raise LinkLost {
  let reply = link.live.send(args) catch {
    err => raise LinkLost("transport error while sending \{args[0]}: \{err}")
  }
  // 帧错可能藏在数组元素里（`MGET`/`SCAN` 的某个元素坏掉），所以用递归拦。
  // 顶层 `Error` 与服务端回的 `-ERR` 在这里分家：前者是连接坏了（建），后者是命令失败（不建）。
  match framing_error_of(reply) {
    Some(msg) =>
      // 帧读坏了就是连接坏了：**不许**把它降级成「值不存在」（`$-1` 的语义）。
      // `read_bulk` 里 `read_exactly` 失败也走到这一档——上游把它兜成一条
      // `Connection closed while reading bulk reply` 的 `Error`；以前这条只会被映射成
      // store error，连接既不关也不重建，错位字节留在读缓冲里，之后每条命令都错下去。
      raise LinkLost("cannot read reply of \{args[0]}: \{msg}")
    // 服务端回的错：连接本身是好的，原样交给 `ask` 映射
    None => reply
  }
}

///|
/// 错位即重建：关掉坏连接、按原参数重连一次、把这条命令重放一次。
/// 坏连接必须先**真关掉**——留着不用也没用，两个读者挂同一个 fd 会踩异步运行时的
/// `wait_read` 断言，那是整进程 abort，不是一条命令失败。
async fn rebuild(link : Link) -> Unit raise @port.TokenError {
  if link.closed {
    raise @port.Store(
      "redis store is closed: the connection failed while shutting down, so it is not rebuilt (a rebuilt connection would have no owner to close it)",
    )
  }
  link.live.close()
  match link.spec {
    None =>
      raise @port.Store(
        "redis connection is broken and this store was not opened with RedisStore::open, so it has no connect parameters to rebuild with",
      )
    Some(spec) => link.live = dial(spec)
  }
}

///|
/// 连接层失败之后的弥补。重连失败、重放再失败都把错误如实上抛，不再试第二次：
/// 这一档的成因是这条连接上的帧边界坏了，不是网络抖动。
async fn recover(
  link : Link,
  args : Array[String],
  why : String,
) -> @redis_client.RedisValue raise @port.TokenError {
  if !replayable(args) {
    raise @port.Store(
      "\{why} (not replayed: \{args[0]} is take-and-delete, replaying it would report a missing key instead of a broken connection)",
    )
  }
  rebuild(link)
  ask_once(link, args) catch {
    LinkLost(again) =>
      raise @port.Store(
        "reconnected but \{args[0]} still failed: \{again} (first failure: \{why})",
      )
  }
}

///|
pub async fn RedisStore::ask(
  self : RedisStore,
  args : Array[String],
) -> @redis_client.RedisValue raise @port.TokenError {
  let link = self.link()
  // 关掉之后不发命令：连接已经被 `close()` 交还给内核了，拿它发只会拿到一堆假的
  // `LinkLost`，再去重建又造出一条没人关的连接。所以在两个位置各拦一次（进锁前、等锁后）。
  if link.closed {
    raise @port.Store("redis store is closed")
  }
  // 「写命令 + 读应答」是一个不可分割的动作，闸就压在整段上：两个任务交替读写会各自
  // 读到对方的 RESP 帧（`PEXPIREAT` 读成别的帧 ⇒ cannot set expiry；`GET` 读到别人的
  // `$-1` ⇒ 在线的会话被判成 UnknownToken），最坏两个读者挂同一个 fd，撞上运行时的
  // `wait_read` 断言把整个进程 abort。闸只覆盖这一段，不覆盖它上面的 CAS/重试语义。
  link.mu.acquire()
  // 清理走 errdefer 而不是 catch：将来 catch 不再捕获取消，拿它放闸会在取消路径上漏闸
  errdefer link.mu.release()
  // 等闸期间可能被 `close()`（它在另一个协程里同步跑完）：置了 closed 就不再碰连接。
  if link.closed {
    raise @port.Store("redis store is closed")
  }
  let reply = ask_once(link, args) catch {
    LinkLost(why) => recover(link, args, why)
  }
  // 服务端回的错（`-ERR …` / `-WRONGTYPE …` / `-NOAUTH …`）连接是好的，但在端口的失败
  // 词汇里只有 `Store` 这一档：**不能当值返回**。`get` 若把它当空值，上层就把「命令失败」
  // 读成「这条会话不存在」，和这次要消灭的那类假象同形。
  // 这一档的 raise 必须发生在 release 之前，否则 `errdefer` 会再放一次闸。
  match reply {
    @redis_client.RedisValue::Error(msg) =>
      raise @port.Store("\{args[0]} failed: \{msg}")
    other => {
      link.mu.release()
      other
    }
  }
}

///|
fn text_of(reply : @redis_client.RedisValue) -> String? {
  match reply {
    @redis_client.RedisValue::BulkString(Some(v)) => Some(v)
    @redis_client.RedisValue::SimpleString(v) => Some(v)
    _ => None
  }
}

///|
fn int_of(reply : @redis_client.RedisValue) -> Int64? {
  match reply {
    @redis_client.RedisValue::Integer(v) => Some(v.to_int64())
    // EXISTS / TTL 这类回复在个别服务端版本上是简单字符串，取不到就当 0
    _ => None
  }
}

///|
fn rows_of(reply : @redis_client.RedisValue) -> Array[@redis_client.RedisValue] {
  match reply {
    @redis_client.RedisValue::Array(items) => items
    _ => []
  }
}

///|
async fn RedisStore::read_raw(
  self : RedisStore,
  key : String,
) -> String? raise @port.TokenError {
  text_of(self.ask(["GET", key]))
}

///|
/// 写一个键。`expire_at <= 0` 是不不过期的持久键（内存版同款口径）。
async fn RedisStore::write_raw(
  self : RedisStore,
  key : String,
  payload : String,
  expire_at : Int64,
) -> Unit raise @port.TokenError {
  if expire_at > 0L {
    let _ = self.ask(["SET", key, payload])
    // 绝对到期点要分两步：`SET ... PXAT` 是 Redis 6.0+ 才认的，我们部署的 5.0.4 直接
    // `ERR syntax error`，而独立的 `PEXPIREAT`（2.6+）两台都通。
    // PEXPIREAT 没成功就把刚写进去的键删掉——留一个永不过期的会话键，
    // 等于把"过期即回收"这条契约悄悄换成"泄漏"，而且不会有任何用例变红。
    let stamped = int_of(self.ask(["PEXPIREAT", key, expire_at.to_string()]))
    match stamped {
      Some(1L) => ()
      _ => {
        let _ = self.delete_keys([key])
        raise @port.Store("cannot set expiry on \{key}")
      }
    }
  } else {
    let _ = self.ask(["SET", key, payload])
  }
}

///|
async fn RedisStore::delete_keys(
  self : RedisStore,
  keys : Array[String],
) -> Unit raise @port.TokenError {
  if !keys.is_empty() {
    let _ = self.ask(["DEL", ..keys])
  }
}

///|
/// 批量读：一次 MGET 拿多个键，缺失项是 `BulkString(None)`（**不是**字符串 "null"，
/// 那是 typed `to_array` 的渲染，这里刻意不走它）。顺序与入参一致。
async fn RedisStore::read_many(
  self : RedisStore,
  keys : Array[String],
) -> Array[(String, String?)] raise @port.TokenError {
  let out : Array[(String, String?)] = []
  let total = keys.length()
  let mut start = 0
  while start < total {
    let stop = if start + mget_chunk > total {
      total
    } else {
      start + mget_chunk
    }
    let slice : Array[String] = []
    for i in start..<stop {
      slice.push(keys[i])
    }
    let items = rows_of(self.ask(["MGET", ..slice]))
    for i in 0..<slice.length() {
      let value = if i < items.length() { text_of(items[i]) } else { None }
      out.push((slice[i], value))
    }
    start = stop
  }
  out
}

///|
/// 按模式扫键（只服务 `sweep` 这种维护动作，端口层不暴露裸扫描）。
/// `SCAN` 的回复是 `[游标, [键表]]` 那层嵌套，typed `scan` 啃不动，这里自己解。
pub async fn RedisStore::scan_keys(
  self : RedisStore,
  pattern : String,
) -> Array[String] raise @port.TokenError {
  let found : Array[String] = []
  let mut cursor = "0"
  let mut rounds = 0
  while true {
    let parts = rows_of(
      self.ask(["SCAN", cursor, "MATCH", pattern, "COUNT", "500"]),
    )
    if parts.length() < 2 {
      break
    }
    let next = text_of(parts[0]).unwrap_or("0")
    for item in rows_of(parts[1]) {
      match text_of(item) {
        Some(key) => found.push(key)
        None => ()
      }
    }
    rounds += 1
    if next == "0" || rounds > 2000 {
      break
    }
    cursor = next
  }
  found
}

///|
async fn RedisStore::index_members(
  self : RedisStore,
) -> Array[String] raise @port.TokenError {
  let tokens : Array[String] = []
  for
    item in rows_of(self.ask(["ZRANGE", self.keys.session_index(), "0", "-1"])) {
    match text_of(item) {
      Some(token) => tokens.push(token)
      None => ()
    }
  }
  tokens
}

///|
/// 族记录的 CAS 更新：读现值→纯函数改→整块比对写回，失败重读重试。
/// `edit` 返回"是否真的需要落盘"，返回 `false` 就是空操作（幂等性靠它）。
async fn RedisStore::update_family(
  self : RedisStore,
  login_id : String,
  edit : (@port.FamilyRecord) -> Bool,
) -> Unit raise @port.TokenError {
  let key = self.keys.family(login_id)
  let mut attempt = 0
  while attempt < cas_retries {
    attempt += 1
    let current = self.read_raw(key)
    let record = match current {
      None => @port.FamilyRecord::empty(login_id)
      Some(blob) =>
        match @port.FamilyRecord::decode(blob) {
          // 解不开就按空族重建——与内存版 `load_family` 同一判据，两边才不会各修一套
          None => @port.FamilyRecord::empty(login_id)
          Some(decoded) => decoded
        }
    }
    if edit(record) {
      let ttl = record.max_expire()
      let expect_mode = match current {
        None => "0"
        Some(_) => "1"
      }
      let expect_blob = match current {
        None => ""
        Some(blob) => blob
      }
      let reply = self.ask([
        "EVAL",
        family_cas_script,
        "1",
        key,
        expect_mode,
        expect_blob,
        record.encode(),
        ttl.to_string(),
      ])
      match int_of(reply) {
        Some(1L) => return
        Some(_) => ()
        None =>
          raise @port.Store("family CAS reply is not an integer for \{key}")
      }
    } else {
      return
    }
  }
  raise @port.Store("family CAS retries exhausted for \{key}")
}

///|
/// 族成员的纯函数改写：摘掉 `tokens` 里的成员，成员集合真变了才推版本号
pub fn family_drop(record : @port.FamilyRecord, tokens : Array[String]) -> Bool {
  let before = record.members.length()
  record.members = record.members.filter((m : @port.FamilyMember) => {
    !tokens.contains(m.token)
  })
  let changed = record.members.length() != before
  if changed {
    record.version += 1L
  }
  changed
}

///|
async fn RedisStore::index_add(
  self : RedisStore,
  token : String,
  login_time : Int64,
) -> Unit raise @port.TokenError {
  let _ = self.ask([
    "ZADD",
    self.keys.session_index(),
    login_time.to_string(),
    token,
  ])
}

///|
async fn RedisStore::index_drop(
  self : RedisStore,
  tokens : Array[String],
) -> Unit raise @port.TokenError {
  if !tokens.is_empty() {
    let _ = self.ask(["ZREM", self.keys.session_index(), ..tokens])
  }
}

///|
/// 改写 `T:` 记录的状态与到期时刻（`None` 表示只搬到期点、不动状态）
async fn RedisStore::revise_token(
  self : RedisStore,
  token : String,
  status : @port.SessionStatus?,
  logical_expire_at : Int64,
  key_expire_at : Int64,
) -> Unit raise @port.TokenError {
  let key = self.keys.token(token)
  match self.read_raw(key) {
    None => ()
    Some(blob) =>
      match @port.SessionRecord::decode(blob) {
        None => ()
        Some(record) => {
          match status {
            Some(s) => record.status = s
            None => ()
          }
          record.expire_at = logical_expire_at
          let _ = self.write_raw(key, record.encode(), key_expire_at)
        }
      }
  }
}

///|
/// 令牌前缀，`RemoveKeys` 靠它认出哪些键是会话、顺带收索引
fn RedisStore::token_prefix(self : RedisStore) -> String {
  self.keys.token("")
}

///|
/// 去掉固定头部取 token。逐字符数过去而不是按字节切片——realm/token 都可能含非 ASCII，
/// 字节数与字符数不一致时切片会切错位（内存版 `strip_head` 同一把尺子）。
pub fn strip_head(text : String, head : String) -> String {
  let skip = head.length()
  let buf = StringBuilder()
  let mut i = 0
  for c in text.iter() {
    if i >= skip {
      buf.write_char(c)
    }
    i += 1
  }
  buf.to_string()
}

///|
/// 登录序比较，与内存版 `listing_newer` 逐字同尺：登录时刻新的在前，同刻按 token 字典序倒排。
pub fn listing_newer(
  a : @port.SessionListing,
  b : @port.SessionListing,
) -> Bool {
  a.login_time > b.login_time ||
  (a.login_time == b.login_time && a.token > b.token)
}

///|
/// 游标之后的判定，与内存版 `sits_after` 同尺
pub fn sits_after(
  item : @port.SessionListing,
  cursor : (Int64, String),
) -> Bool {
  item.login_time < cursor.0 ||
  (item.login_time == cursor.0 && item.token < cursor.1)
}

///|
/// 按 `listing_newer` 把条目排成"新在前"。与内存版同一套插入排序：
/// 在线规模是"一个 realm 的会话数"，这里要的是**与参考实现逐字同序**，不是性能。
pub fn sort_listings(
  items : Array[@port.SessionListing],
) -> Array[@port.SessionListing] {
  let mut sorted : Array[@port.SessionListing] = []
  for item in items {
    let mut pos = 0
    while pos < sorted.length() && listing_newer(sorted[pos], item) {
      pos += 1
    }
    let merged : Array[@port.SessionListing] = []
    let n = sorted.length()
    let mut i = 0
    while i < n {
      if i == pos {
        merged.push(item)
      }
      merged.push(sorted[i])
      i += 1
    }
    if pos >= n {
      merged.push(item)
    }
    sorted = merged
  }
  sorted
}

///|
pub async fn RedisStore::scan_sessions(
  self : RedisStore,
  filter : @port.SessionFilter,
  cursor : String,
  limit : Int,
) -> @port.SessionPage raise @port.TokenError {
  let size = @port.clamp_page_size(limit)
  let prefix = self.token_prefix()
  let tokens = self.index_members()
  let keys : Array[String] = []
  for token in tokens {
    keys.push(prefix + token)
  }
  let pairs = self.read_many(keys)
  let after = match @port.parse_cursor(cursor) {
    None => (0L, "")
    Some(pair) => pair
  }
  let has_cursor = !cursor.is_empty()
  let all : Array[@port.SessionListing] = []
  for (key, payload) in pairs {
    match payload {
      None => ()
      Some(blob) =>
        match @port.SessionRecord::decode(blob) {
          None => ()
          Some(record) => {
            let hit_login = filter.login_id.is_empty() ||
              record.login_id == filter.login_id
            let hit_device = filter.device.is_empty() ||
              record.device.id == filter.device
            if hit_login && hit_device {
              all.push(
                @port.SessionListing::make(
                  strip_head(key, prefix),
                  record.login_id,
                  record.device.id,
                  record.login_time,
                  record.expire_at,
                ),
              )
            }
          }
        }
    }
  }
  let sorted = sort_listings(all)
  let items : Array[@port.SessionListing] = []
  for item in sorted {
    let keep = !has_cursor || sits_after(item, after)
    if keep && items.length() < size {
      items.push(item)
    }
  }
  let next_cursor = if items.length() < size {
    ""
  } else {
    @port.make_cursor(items[items.length() - 1])
  }
  @port.SessionPage::make(items, next_cursor)
}

///|
pub async fn RedisStore::take(
  self : RedisStore,
  key : String,
) -> String? raise @port.TokenError {
  text_of(self.ask(["EVAL", get_and_del_script, "1", key]))
}

///|
pub async fn RedisStore::sweep_at(
  self : RedisStore,
  now : Int64,
) -> Int raise @port.TokenError {
  let mut cleaned = 0
  // ① 族：过期成员回收，成员对应的 `T:` 已不在也回收；
  //    会话还在但 `e` 与族里不一致时以会话为准修（续期只写 `T:` 不写族会留下这种偏差）。
  //    版本号只随成员增删走，单纯修 `e` 不推。
  let family_pattern = self.keys.family("") + "*"
  for fkey in self.scan_keys(family_pattern) {
    match self.read_raw(fkey) {
      None => ()
      Some(blob) =>
        match @port.FamilyRecord::decode(blob) {
          None => ()
          Some(record) => {
            let (alive, dropped) = record.without_expired(now)
            let session_keys : Array[String] = []
            for m in alive {
              session_keys.push(self.keys.token(m.token))
            }
            let sessions = self.read_many(session_keys)
            let kept : Array[@port.FamilyMember] = []
            let mut pruned = 0
            let mut fixed = 0
            let mut slot = 0
            for m in alive {
              let payload = if slot < sessions.length() {
                sessions[slot].1
              } else {
                None
              }
              slot += 1
              match payload {
                None => pruned += 1
                Some(session_blob) =>
                  match @port.SessionRecord::decode(session_blob) {
                    None => pruned += 1
                    Some(session) =>
                      if session.expire_at != m.expire_at {
                        kept.push(
                          @port.FamilyMember::make(
                            m.device,
                            m.token,
                            session.expire_at,
                            m.login_time,
                          ),
                        )
                        fixed += 1
                      } else {
                        kept.push(m)
                      }
                  }
              }
            }
            let membership_changed = kept.length() != record.members.length()
            if dropped > 0 || membership_changed || fixed > 0 {
              cleaned += dropped
              cleaned += pruned
              if kept.is_empty() {
                let _ = self.delete_keys([fkey])
              } else {
                record.members = kept
                if membership_changed {
                  record.version += 1L
                }
                let ttl = record.max_expire()
                let expect_mode = "1"
                let reply = self.ask([
                  "EVAL",
                  family_cas_script,
                  "1",
                  fkey,
                  expect_mode,
                  blob,
                  record.encode(),
                  ttl.to_string(),
                ])
                match int_of(reply) {
                  Some(1L) => ()
                  // 族正被并发改写：这一轮跳过，下一轮 sweep 再收（不整块覆盖别人的写）
                  _ => ()
                }
              }
            }
          }
        }
    }
  }
  // ② 活会话索引：`T:` 已不存在的成员收掉。这一步是"索引不裁决"的另一半——
  //    留着脏成员只会让枚举多读一次空载荷，但键数会单调增长。
  let tokens = self.index_members()
  let keys : Array[String] = []
  for token in tokens {
    keys.push(self.keys.token(token))
  }
  let stale : Array[String] = []
  let pairs = self.read_many(keys)
  let mut idx = 0
  for (_, payload) in pairs {
    // 载荷取不到，或取到了却解不成会话记录（索引指向垃圾）⇒ 都算脏成员
    let dead = match payload {
      None => true
      Some(blob) => @port.SessionRecord::decode(blob) is None
    }
    if dead {
      stale.push(tokens[idx])
    }
    idx += 1
  }
  let _ = self.index_drop(stale)
  cleaned + stale.length()
}

///|
pub async fn RedisStore::apply_patch(
  self : RedisStore,
  patch : @port.FamilyPatch,
) -> Unit raise @port.TokenError {
  match patch {
    @port.AddToken(login_id, device, token, expire_at, login_time) => {
      let _ = self.update_family(login_id, (record : @port.FamilyRecord) => {
        if record.has_token(token) {
          // 已在族里就不动版本号：重复投递必须无副作用
          false
        } else {
          record.members.push(
            @port.FamilyMember::make(device, token, expire_at, login_time),
          )
          record.version += 1L
          true
        }
      })
      let _ = self.index_add(token, login_time)
    }
    @port.MarkStatus(tokens, status, deadline) =>
      for token in tokens {
        let _ = self.revise_token(token, Some(status), deadline, deadline)
      }
    @port.RemoveTokens(login_id, tokens) => {
      let session_keys : Array[String] = []
      for token in tokens {
        session_keys.push(self.keys.token(token))
      }
      let _ = self.delete_keys(session_keys)
      let _ = self.index_drop(tokens)
      let _ = self.update_family(login_id, (record : @port.FamilyRecord) => {
        family_drop(record, tokens)
      })
    }
    @port.ForgetTokens(login_id, tokens) => {
      // 与 RemoveTokens 的唯一差别：不动 `T:` 键，也不动索引——
      // 墓碑要留着让对端读到精确原因，而内存版枚举的就是"还在的 `T:` 键"这一集
      let _ = self.update_family(login_id, (record : @port.FamilyRecord) => {
        family_drop(record, tokens)
      })
    }
    @port.RefreshLogin(login_id, token, login_time) => {
      let _ = self.update_family(login_id, (record : @port.FamilyRecord) => {
        record.refresh_login(token, login_time)
      })
      let _ = self.index_add(token, login_time)
    }
    @port.TouchExpire(
      login_id,
      device,
      token,
      logical_expire_at,
      login_time,
      key_expire_at
    ) => {
      let _ = self.revise_token(token, None, logical_expire_at, key_expire_at)
      let _ = self.update_family(login_id, (record : @port.FamilyRecord) => {
        record.touch_expire(device, token, logical_expire_at, login_time)
      })
      // 族里原本没有这成员时，`touch_expire` 会补上并按"增"推版本号；索引同样补一次
      let _ = self.index_add(token, login_time)
    }
    @port.PutRecord(key, payload, expire_at) => {
      let _ = self.write_raw(key, payload, expire_at)
    }
    @port.RemoveKeys(keys) => {
      let prefix = self.token_prefix()
      let dropped : Array[String] = []
      for key in keys {
        if key.has_prefix(prefix) {
          dropped.push(strip_head(key, prefix))
        }
      }
      let _ = self.delete_keys(keys)
      let _ = self.index_drop(dropped)
    }
  }
}

///|
pub impl @port.TokenStore for RedisStore with fn get(self, key) {
  self.read_raw(key)
}

///|
pub impl @port.TokenStore for RedisStore with fn set(
  self,
  key,
  payload,
  expire_at,
) {
  self.write_raw(key, payload, expire_at)
}

///|
pub impl @port.TokenStore for RedisStore with fn del(self, keys) {
  self.delete_keys(keys)
}

///|
pub impl @port.TokenStore for RedisStore with fn get_and_del(self, key) {
  self.take(key)
}

///|
pub impl @port.TokenStore for RedisStore with fn apply(self, patch) {
  self.apply_patch(patch)
}

///|
pub impl @port.TokenStore for RedisStore with fn sweep(self, now) {
  self.sweep_at(now)
}

///|
pub impl @port.TokenStore for RedisStore with fn get_many(self, keys) {
  self.read_many(keys)
}

///|
pub impl @port.TokenStore for RedisStore with fn list_sessions(
  self,
  filter,
  cursor,
  limit,
) {
  self.scan_sessions(filter, cursor, limit)
}

///|
pub extend RedisStore with @port.TokenStore::{
  get,
  set,
  del,
  get_and_del,
  apply,
  sweep,
  get_many,
  list_sessions,
}
