import Foundation

/// 赛季数据仓储 + 看板组装。对应 server.js 的 store / refreshEvent / boardOf。
/// 用 actor 保证多线程（WebView 回调线程各异）下的状态安全。
actor BoardStore {
    static let shared = BoardStore()

    /// 赛季磁盘缓存格式版本（见 primeCache 的说明）。改动赛程数据结构 / 合并逻辑时 +1。
    private static let cacheVersion = 2

    struct Record {
        var matches: [KBMatch] = []
        var updatedAt: TimeInterval = 0
        var error: String? = nil
    }

    // MARK: - 配置（与 server.js 默认一致）

    /// 单位统一为**毫秒**：`ttlOf` 的返回值在使用处（stale 计算）会 `/1000` 转成秒。
    /// 此前 `archiveTTL` 写成秒（365*24*3600），/1000 后只剩 31 536 秒 ≈ 26 小时，
    /// 导致历史赛事隔天就被误判为「数据已过期」——而历史数据本身永不变化。
    private let pollMs: TimeInterval = 20_000        // 进行中赛季刷新间隔
    private let historyMs: TimeInterval = 600_000    // 已结束赛季缓存时长
    private let rtTTL: TimeInterval = 20             // 实时通道 TTL（秒，与 at 同口径）
    private let archiveTTL: TimeInterval = 365 * 24 * 3600 * 1000

    private var events: [KBEvent] = []
    private var store: [String: Record] = [:]
    private var inFlight: [String: Task<Void, Never>] = [:]
    /// 赛事最近一次刷新失败的时间戳（用于失败冷却，避免每次 board() 都同步重拉）
    private var lastFailAt: [String: TimeInterval] = [:]
    /// 玩加 live 赛程最近一次成功拉取的时间戳（board(force) 的 10s 去重窗口）
    private var lastWpPullAt: [String: TimeInterval] = [:]

    private var kplState = RealtimeState()   // 官方通道
    private var rtState = RealtimeState()    // PandaScore 通道

    // MARK: - 初始化

    /// 是否已 bootstrap。WKWebView 在 makeNSView 里就开始加载页面，
    /// 而 bootstrap() 在 RootView.task 里才执行 —— 早期进来的 /api/events
    /// 请求会拿到空列表、defaultId 为空，前端将停在「连接中」。
    private var bootstrapped = false

    /// 保证只跑一次且线程安全：所有 API 路由先 await 这个再取数据。
    func ensureBootstrapped() async {
        if bootstrapped { return }
        bootstrap()
    }

    func bootstrap() {
        events = loadEvents()
        primeCache()
        bootstrapped = true
    }

    private func loadEvents() -> [KBEvent] {
        // `KPL_EVENTS_FILE` 供命令行验证（脱离 Bundle 跑数据层时指向 events.json），与 ToolsStore 一致
        let envPath = ProcessInfo.processInfo.environment["KPL_EVENTS_FILE"] ?? ""
        let url: URL? = envPath.isEmpty
            ? Bundle.main.url(forResource: "events", withExtension: "json")
            : URL(fileURLWithPath: envPath)
        guard let url, let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = obj["events"] as? [[String: Any]],
              let json = try? JSONSerialization.data(withJSONObject: arr) else {
            return []
        }
        return (try? JSONDecoder().decode([KBEvent].self, from: json)) ?? []
    }

    var allEvents: [KBEvent] { events }

    /// 按 id 取赛事。
    ///
    /// ⚠️ 只有 id 为空（未指定）时才回落到「进行中 / 首个」赛事；
    /// 显式传了 id 但列表里没有时必须返回 nil —— 早期版本这里无脑回落，
    /// 于是 1.4.0（events.json 还没有 1214）在前端请求 `/api/board?event=1214`
    /// 时把 **2026 春季赛** 的数据当成 1214 返回，还被前端按 1214 的键写进了
    /// IndexedDB 缓存；1.5.0 新增 1214 后直接命中这份脏缓存，看板显示的 1214
    /// 其实是 2026 的 131 场数据。返回 nil 后 board() 会给出「无可用赛事」，
    /// 不会再张冠李戴。
    func event(by id: String?) -> KBEvent? {
        if let id, !id.isEmpty {
            return events.first(where: { $0.id == id })
        }
        return events.first(where: { $0.isActive() }) ?? events.first
    }

    func activeEvent() -> KBEvent? { events.first { $0.isActive() } }

    // MARK: - 磁盘缓存

    private var cacheDir: URL? {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        guard let dir = base?.appendingPathComponent("KPLBoard-MacOS/data", isDirectory: true) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 旧版缓存目录名为 KPLBoard/data，与 ToolsCache 的 KPLBoard-MacOS/tools 不一致。
    /// 升级时把旧赛季缓存平移到新目录，避免首启重新联网抓取所有赛季。
    private func migrateLegacyCacheIfNeeded() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        guard let legacy = base?.appendingPathComponent("KPLBoard/data", isDirectory: true),
              let dir = cacheDir,
              (try? FileManager.default.contentsOfDirectory(atPath: legacy.path)) != nil else { return }
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(atPath: legacy.path)) ?? [] where f.hasSuffix(".json") {
            let from = legacy.appendingPathComponent(f)
            let to = dir.appendingPathComponent(f)
            if (try? to.checkResourceIsReachable()) != true {
                try? fm.moveItem(at: from, to: to)
            }
        }
    }

    private func primeCache() {
        migrateLegacyCacheIfNeeded()
        guard let dir = cacheDir else { return }
        var n = 0
        for ev in events {
            let f = dir.appendingPathComponent("\(ev.id).json")
            guard let data = try? Data(contentsOf: f),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = obj["matches"] as? [[String: Any]], !arr.isEmpty else { continue }
            // 缓存格式版本：v2（1.5.0）起带 "v": 2。旧缓存没有该字段，丢掉的不仅是格式——
            // 老版本把玩加归档缺场的赛程（2026 春 131 / 官方 136）、整季统一推断的 BO
            // （BO7 也写成 5）与误标的「大师/精英」分组都固化在盘里了，归档赛事 TTL 一年
            // 不会再刷。版本不符就跳过，下次打开该赛季时按新逻辑重抓一次。
            if (obj["v"] as? NSNumber)?.intValue != Self.cacheVersion { continue }
            store[ev.id] = Record(matches: decodeMatches(arr),
                                  updatedAt: (obj["updatedAt"] as? NSNumber)?.doubleValue ?? 0)
            n += 1
        }
        if n > 0 { print("[KPL] 已从磁盘缓存恢复 \(n) 个赛季") }
    }

    private func saveCache(_ id: String, _ rec: Record) {
        guard let dir = cacheDir else { return }
        let obj: [String: Any] = ["v": Self.cacheVersion,
                                  "matches": rec.matches.map { $0.dict }, "updatedAt": rec.updatedAt]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        // .atomic：iPad 多窗口 + 轮询下同一赛季文件可能被并发写入，
        // 非原子写入交错会产出损坏 JSON（下次 primeCache 静默解析失败）
        try? data.write(to: dir.appendingPathComponent("\(id).json"), options: .atomic)
    }

    /// 从缓存 JSON 还原 Match（只需还原持久字段，decorate 字段运行时重算）
    private func decodeMatches(_ arr: [[String: Any]]) -> [KBMatch] {
        arr.map { d in
            func side(_ k: String) -> TeamSide {
                let s = d[k] as? [String: Any] ?? [:]
                return TeamSide(id: s.str("id"), name: s.str("name"), icon: s.str("icon"), score: s.num("score"))
            }
            return KBMatch(
                id: d.str("id"), date: d.str("date"), dateLabel: d.str("dateLabel"),
                time: d.str("time"), stage: d.str("stage"), bo: d.num("bo"),
                over: d.boolish("over"), liveFlag: d.boolish("liveFlag"), hasVideo: d.boolish("hasVideo"),
                a: side("a"), b: side("b"),
                legs: (d["legs"] as? [Any] ?? []).map { $0 as? String }
            )
        }
    }

    // MARK: - 刷新

    private func ttlOf(_ ev: KBEvent) -> TimeInterval {
        if ev.mode == "archive" { return archiveTTL }
        return ev.isActive() ? pollMs : historyMs
    }

    /// 刷新某赛事。wait=true 时等待完成，否则后台执行。
    func refresh(_ ev: KBEvent, wait: Bool) async {
        await ensureBootstrapped()
        if let t = inFlight[ev.id] {
            if wait { await t.value }
            return
        }
        let task = Task { await performRefresh(ev) }
        inFlight[ev.id] = task
        if wait { await task.value }
    }

    private func performRefresh(_ ev: KBEvent) async {
        defer { inFlight[ev.id] = nil }
        var rec = store[ev.id] ?? Record()
        do {
            var matches: [KBMatch]
            if ev.mode == "archive" {
                matches = try await WanplusSource.fetchArchiveEvent(ev)
                let bo = WanplusSource.inferBo(matches)
                for i in matches.indices { matches[i].bo = bo }
                // 玩加归档同样会漏场（实测 2026 春 131 / 官方 136、2025 春 134 / 136），
                // 且 bo 是整季统一推断（会把 BO7 也写成 BO5）。用官方全季赛程补齐并
                // 逐场给出真实 bo_total —— 与 live 分支同一套 mergeSchedule。
                if let sid = KPLStatsSource.seasonId(of: ev.id),
                   let official = try? await KPLOfficialSource.fetchSeasonSchedule(seasonId: sid),
                   !official.isEmpty {
                    matches = Self.mergeSchedule(official: official, wanplus: matches)
                }
            } else {
                matches = try await WanplusSource.fetchLiveEvent(ev)
                // 玩加 live 通道只返回「当周」场次（开赛首周仅 3 场），整季赛程缺失。
                // 官方 getScheduleList 带 seasonid 可一次取全季（2027 春季赛 45 场）：
                // 用官方补齐赛程骨架（阶段名 / 时间 / BO / 队标），玩加已有场次保留
                // （它带逐小局 oneScore/twoScore 与 isover/live 标志）。
                if let sid = KPLStatsSource.seasonId(of: ev.id),
                   let official = try? await KPLOfficialSource.fetchSeasonSchedule(seasonId: sid),
                   !official.isEmpty {
                    matches = Self.mergeSchedule(official: official, wanplus: matches)
                }
            }
            WanplusSource.sortMatches(&matches)
            if !matches.isEmpty {
                rec.matches = matches
                rec.updatedAt = Date().timeIntervalSince1970
                rec.error = nil
                lastFailAt.removeValue(forKey: ev.id)
                lastWpPullAt[ev.id] = Date().timeIntervalSince1970
                store[ev.id] = rec
                saveCache(ev.id, rec)
            } else if rec.matches.isEmpty {
                rec.error = rec.error ?? "未获取到赛程数据"
                store[ev.id] = rec
            }
        } catch {
            rec.error = error.localizedDescription
            store[ev.id] = rec
            lastFailAt[ev.id] = Date().timeIntervalSince1970
        }
    }

    /// 官方整季赛程 + 玩加 live 场次 → 合并后的赛程。
    ///
    /// 以官方骨架为准（整季完整、阶段名/时间/BO/队标齐全），玩加里同一场
    /// （按「北京日期 + 归一化队名对」匹配，忽略主客顺序）则沿用玩加版本：
    /// 它带逐小局 `legs` 与 `isover`/`live` 实时标志；官方场次若已开打/结束，
    /// 用官方的大比分覆盖（官方数字最权威），并置 `realtime` 由实时通道再精修。
    private static func mergeSchedule(official: [[String: Any]], wanplus: [KBMatch]) -> [KBMatch] {
        /// 场次匹配键：**日期 + 两支队伍（不看主客顺序）**。
        ///
        /// ⚠️ 不能带主客方向：同一场比赛官方与玩加的 A/B 两侧可能互换
        ///（实测 2026 春季赛：官方「佛山DRG vs KSG」玩加「KSG vs 佛山DRG」、
        /// 官方「成都AG超玩会 vs 重庆狼队」玩加「重庆狼队 vs 成都AG超玩会」），
        /// 只按有序键匹配会让 11 场对不上 → 合并后变成 137 场（重复计数）。
        /// 另外玩加偶尔给 00:00 的占位时间（实测 03-20 00:00 对 03-19 20:00），
        /// 同一天内的匹配不以时间为准。
        func matchKey(_ date: String, _ a: String, _ b: String) -> String {
            let na = normName(a), nb = normName(b)
            return "\(date)|\(na <= nb ? na : nb)|\(na <= nb ? nb : na)"
        }
        var wpIndex: [String: KBMatch] = [:]
        for m in wanplus {
            let k = matchKey(m.date, m.a.name, m.b.name)
            if wpIndex[k] == nil { wpIndex[k] = m }
        }
        var out = KPLOfficialSource.matches(fromSeason: official)
        var used = Set<String>()
        for i in out.indices {
            let m = out[i]
            let k = matchKey(m.date, m.a.name, m.b.name)
            guard let wp = wpIndex[k] else { continue }
            used.insert(wp.id)
            var merged = m
            // 玩加与官方的主客方向可能相反：按队伍名对齐后再搬逐小局
            let swapped = normName(wp.a.name) != normName(m.a.name)
            var legs = wp.legs
            if swapped {
                legs = legs.map { v -> String? in
                    guard let v else { return nil }
                    return v == "A" ? "B" : "A"
                }
            }
            merged.legs = legs
            merged.hasVideo = wp.hasVideo
            merged.liveFlag = wp.liveFlag || m.liveFlag
            if wp.over { merged.over = true }
            if m.over || m.liveFlag {
                // 官方大比分为准；若官方仍 0:0 而玩加有结果（官方偶发滞后）则取玩加
                if m.a.score + m.b.score == 0 && wp.a.score + wp.b.score > 0 && !m.liveFlag {
                    merged.a.score = swapped ? wp.b.score : wp.a.score
                    merged.b.score = swapped ? wp.a.score : wp.b.score
                }
            } else {
                merged.a.score = swapped ? wp.b.score : wp.a.score
                merged.b.score = swapped ? wp.a.score : wp.b.score
            }
            if merged.stage.isEmpty { merged.stage = wp.stage }
            out[i] = merged
        }
        // 官方没收录、玩加才有的场次才补进来。
        // 判重按「两支队伍」看不看日期：玩加偶发把整场日期记错（实测 2026 春
        // 成都AG vs KSG 官方 03-14 20:00，玩加 03-20 00:00，同一比分 1:3），
        // 按「日期 + 队伍」判重会把同一场当两场、总数多 1。官方整季齐全，
        // 凡队伍对在官方出现过的都不再追加。
        var officialPairs = Set(out.map { pairKey($0.a.name, $0.b.name) })
        for wp in wanplus where !used.contains(wp.id) {
            let pk = pairKey(wp.a.name, wp.b.name)
            if officialPairs.contains(pk) { continue }
            out.append(wp)
            officialPairs.insert(pk)
        }
        return out
    }

    /// 只看两支队伍（不看主客顺序）的配对键
    private static func pairKey(_ a: String, _ b: String) -> String {
        let na = normName(a), nb = normName(b)
        return na <= nb ? "\(na)|\(nb)" : "\(nb)|\(na)"
    }

    /// yyyyMMdd 日期键加减天数（北京时间；非法输入原样返回）
    private static func shiftDay(_ key: String, _ delta: Int) -> String {
        guard key.count == 8, let y = Int(key.prefix(4)),
              let m = Int(key.dropFirst(4).prefix(2)), let d = Int(key.suffix(2)) else { return key }
        var comp = DateComponents()
        comp.timeZone = KPLTime.tz
        comp.year = y; comp.month = m; comp.day = d
        guard let date = KPLTime.bjCalendar.date(from: comp),
              let shifted = KPLTime.bjCalendar.date(byAdding: .day, value: delta, to: date) else { return key }
        let c = KPLTime.bjCalendar.dateComponents([.year, .month, .day], from: shifted)
        return String(format: "%04d%02d%02d", c.year ?? y, c.month ?? m, c.day ?? d)
    }

    // MARK: - 实时通道

    private func refreshOfficial() async {
        if Date().timeIntervalSince1970 - kplState.at < rtTTL, kplState.at > 0 { return }
        do {
            let list = try await KPLOfficialSource.fetch()
            kplState.list = list
            kplState.ok = true
            kplState.error = nil
            kplState.updatedAt = Date().timeIntervalSince1970
            kplState.seen = list.count
        } catch {
            kplState.ok = false
            kplState.error = error.localizedDescription
            if kplState.updatedAt == 0 { kplState.updatedAt = Date().timeIntervalSince1970 }
        }
        kplState.at = Date().timeIntervalSince1970
    }

    private func refreshPanda() async {
        if Date().timeIntervalSince1970 - rtState.at < rtTTL, rtState.at > 0 { return }
        do {
            let list = try await PandaScoreSource.fetch(dateKey: KPLTime.bjDateKey())
            rtState.list = list
            rtState.ok = true
            rtState.error = nil
            rtState.updatedAt = Date().timeIntervalSince1970
            rtState.seen = list.count
        } catch {
            rtState.ok = false
            rtState.error = error.localizedDescription
            if rtState.updatedAt == 0 { rtState.updatedAt = Date().timeIntervalSince1970 }
        }
        rtState.at = Date().timeIntervalSince1970
    }

    /// 与 server.js /api/board 一致：首次请求同步等待（最多 6s），之后后台刷新。
    /// `force=true`（用户手动刷新）：两条实时通道**无视 20s TTL 立即重打上游**，
    /// 并且都等完成（各自请求自带 12s 超时兜底）——比赛刚打完时点刷新必须
    /// 马上看到最终比分，而不是等下一个轮询周期；也不取消任何一条通道，
    /// 避免把正在成功的通道打成 error 态。
    func ensureRealtimeChannels(force: Bool = false) async {
        if force {
            // 清掉两个通道的去重时间戳，让 refreshOfficial/Panda 的 TTL 检查放行
            kplState.at = 0
            rtState.at = 0
            // 两条通道并发、全部等完（不 cancelAll：取消会让 catch 把成功通道标成失败）
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.refreshOfficial() }
                group.addTask { await self.refreshPanda() }
                await group.waitForAll()
            }
            return
        }
        // `first` 用「上次成功时间」判定：官方通道成功后 rtState.at 会被写入，
        // 不再每次都进等待分支（此前因 at 恒为 0 导致每轮都白等）。
        let first = kplState.at == 0 || rtState.at == 0
        if first {
            // 关键：刷新的两个任务必须是 TaskGroup **自己的子任务**。
            // 此前在外层用 Task 创建再 `await a.value` 作为子任务挂起，
            // `cancelAll()` 只能取消 group 的子任务、无法取消外层的 a/b，
            // 结果 6s 上限形同虚设（要等两者各自 12s 超时跑完）。
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.refreshOfficial() }
                group.addTask { await self.refreshPanda() }
                group.addTask { try? await Task.sleep(nanoseconds: 6_000_000_000) }
                _ = await group.next()      // 任一完成（含 6s 超时）即继续
                group.cancelAll()           // 现在才能真正取消未完成的刷新
            }
        } else {
            async let a: Void = refreshOfficial()
            async let b: Void = refreshPanda()
            _ = await (a, b)
        }
    }

    // MARK: - 看板组装

    func board(eventId: String?, stage: String?, force: Bool = false) async -> [String: Any] {
        await ensureBootstrapped()
        let ev = event(by: eventId)
        guard let ev else { return ["ok": false, "error": "无可用赛事"] }

        let active = ev.isActive()
        if active { await ensureRealtimeChannels(force: force) }

        // 手动刷新：玩加 live 赛程也重拉一次（isover 标志可能滞后于实时通道）。
        // 10s 去重窗口：防止用户连点刷新导致整周赛程被反复全量重下；
        // 时间戳在 performRefresh 成功路径里写，失败不占用窗口。
        if force, ev.mode == "live",
           Date().timeIntervalSince1970 - (lastWpPullAt[ev.id] ?? 0) > 10 {
            await refresh(ev, wait: true)
        }

        let rec = store[ev.id]
        // 失败冷却：失败后 matches 仍为空，若不设冷却，之后每次 board() 都会
        // 走 `wait: true` 同步全量重拉（按周串行 N 个请求）→ 弱网下每进一次
        // 看板都卡十几秒。这里给失败加 30s 最短重试间隔。
        let failedRecently = rec.map { $0.error != nil &&
            Date().timeIntervalSince1970 - lastFailAt[ev.id, default: 0] < 30 } ?? false
        if (rec == nil || rec?.matches.isEmpty == true) && !failedRecently {
            await refresh(ev, wait: true)
        } else if active, let r = rec, Date().timeIntervalSince1970 - r.updatedAt > ttlOf(ev) / 1000 {
            Task { await self.refresh(ev, wait: false) }
        }

        let base = store[ev.id] ?? Record()
        var src = base.matches                     // 复制，避免污染缓存
        var kMatched = 0, rMatched = 0
        if active {
            kMatched = Aggregator.applyOfficial(&src, state: kplState)
            rMatched = Aggregator.applyRealtime(&src, state: rtState)
        }
        kplState.matched = kMatched
        rtState.matched = rMatched
        let rtCount = Aggregator.decorate(&src)

        let filtered = (stage?.isEmpty == false) ? src.filter { $0.stage == stage } : src

        var board: [String: Any] = [
            "ok": true,
            "serverTime": Int(Date().timeIntervalSince1970 * 1000),
            "event": eventDict(ev),
            "stage": stage ?? "",
            "stages": Aggregator.collectStages(src),
            "summary": Aggregator.buildSummary(filtered),
            "standings": Aggregator.buildGroupedStandings(filtered, ev: ev),
            "matches": filtered.map { $0.dict },
            "updatedAt": Int(base.updatedAt * 1000),
            "error": base.error as Any,
            "stale": (Date().timeIntervalSince1970 - base.updatedAt) > ttlOf(ev) / 1000 * 3,
        ]
        if active {
            board["realtime"] = [
                "enabled": true,
                "ok": kplState.ok || rtState.ok,
                "source": "KPL官方 · PandaScore",
                "updatedAt": Int(max(kplState.updatedAt, rtState.updatedAt) * 1000),
                "matched": rtCount,
                "officialMatched": kplState.matched,
                "seen": kplState.seen,
                "error": kplState.ok ? NSNull() : (kplState.error as Any),
            ]
        } else {
            board["realtime"] = NSNull()
        }
        return board
    }

    func eventDict(_ ev: KBEvent) -> [String: Any] {
        ["id": ev.id, "name": ev.name, "short": ev.short ?? ev.name,
         "year": ev.year ?? 0, "category": ev.category ?? "", "mode": ev.mode,
         "start": ev.start ?? "", "end": ev.end ?? "",
         "grouped": ev.grouped ?? false, "active": ev.isActive()]
    }

    /// /api/events
    func eventsPayload() async -> [String: Any] {
        await ensureBootstrapped()
        let list = events.map { ev -> [String: Any] in
            let rec = store[ev.id]
            return [
                "id": ev.id, "name": ev.name, "short": ev.short ?? ev.name,
                "year": ev.year ?? 0, "category": ev.category ?? "", "mode": ev.mode,
                "start": ev.start ?? "", "end": ev.end ?? "", "grouped": ev.grouped ?? false,
                "active": ev.isActive(),
                "loaded": rec?.matches.isEmpty == false,
                "matchCount": rec?.matches.count ?? 0,
                "updatedAt": Int((rec?.updatedAt ?? 0) * 1000),
            ]
        }
        return ["ok": true, "events": list, "defaultId": event(by: nil)?.id ?? ""]
    }

    /// /api/health
    func healthPayload() async -> [String: Any] {
        await ensureBootstrapped()
        // 让健康检查也反映两条实时通道的真实状态（TTL 缓存，不会每次都打接口）
        if activeEvent() != nil { await ensureRealtimeChannels() }
        let info = events.filter { store[$0.id] != nil }.map { ev -> [String: Any] in
            let rec = store[ev.id]!
            return ["id": ev.id, "name": ev.name, "count": rec.matches.count,
                    "updatedAt": Int(rec.updatedAt * 1000), "error": rec.error as Any]
        }
        let active = activeEvent()
        let officialDict: [String: Any] = [
            "enabled": true, "source": KPLOfficialSource.endpoint,
            "ok": kplState.ok, "updatedAt": Int(kplState.updatedAt * 1000),
            "matched": kplState.matched, "seen": kplState.seen,
            "error": kplState.error as Any,
        ]
        let pandaDict: [String: Any] = [
            "enabled": true, "source": PandaScoreSource.endpoint,
            "ok": rtState.ok, "updatedAt": Int(rtState.updatedAt * 1000),
            "matched": rtState.matched, "error": rtState.error as Any,
        ]
        let activeDict: Any = active == nil ? NSNull() : ["id": active!.id, "name": active!.name]
        let rtDict: [String: Any] = [
            "enabled": true,
            "activeEvent": activeDict,
            "official": officialDict,
            "pandascore": pandaDict,
        ]
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let out: [String: Any] = [
            "ok": true,
            "version": version,
            "total": events.count,
            "cached": info.count,
            "events": info,
            "realtime": rtDict,
        ]
        return out
    }

    func refreshAll() async {
        for ev in events where ev.mode == "live" {
            await refresh(ev, wait: false)
        }
    }

    /// 读取某赛事的当前缓存记录（供 /api/refresh 返回最新 updatedAt）
    func cachedRecord(of eventId: String) -> Record? {
        store[eventId]
    }
}
