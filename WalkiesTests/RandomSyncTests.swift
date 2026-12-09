import CoreLocation
import Foundation
import Testing
@testable import Walkies

/// Random runs of three phones on one account: two signed in from the start and one
/// that starts as a guest and signs in partway. Walks are recorded, step counts come
/// in late, places are added and deleted, syncs fail or the app is killed mid-sync,
/// phones relaunch, sign out, sign back in and reinstall. Whatever order that happens
/// in, three things must hold:
///
/// - Sign out never says everything's saved while something isn't in the account.
/// - No walk is ever lost, and the account ends up with each walk's step count.
/// - Once every phone syncs, they all have the whole account.
///
/// Each seed is one run. A failing one prints its seed and every step, and replays
/// exactly with WALKIES_SYNC_SEED=<seed>. WALKIES_SYNC_SEEDS=<count> runs more seeds, from
/// WALKIES_SYNC_FIRST_SEED (1 unless set; CI sets a new one each run).
@MainActor
@Suite(.serialized)
struct RandomSyncTests {
    nonisolated static let seeds: [UInt64] = {
        let env = ProcessInfo.processInfo.environment
        if let one = env["WALKIES_SYNC_SEED"].flatMap(UInt64.init) { return [one] }
        let count = env["WALKIES_SYNC_SEEDS"].flatMap(Int.init) ?? 25
        // CI starts somewhere new each run, so the seeds tried add up over time.
        let first = env["WALKIES_SYNC_FIRST_SEED"].flatMap(UInt64.init) ?? 1
        return (0..<UInt64(max(count, 1))).map { first + $0 }
    }()

    @Test(arguments: seeds)
    func noWalkIsLostWhateverOrderThingsHappenIn(seed: UInt64) async throws {
        let previousCounting = UserDefaults.standard.object(forKey: "countSteps")
        UserDefaults.standard.set(true, forKey: "countSteps")
        defer {
            if let previousCounting { UserDefaults.standard.set(previousCounting, forKey: "countSteps") }
            else { UserDefaults.standard.removeObject(forKey: "countSteps") }
        }
        let run = SyncRun(seed: seed)
        defer { run.cleanUp() }
        do {
            try await run.play(steps: 60)
            if ProcessInfo.processInfo.environment["WALKIES_SYNC_LOG"] != nil {
                print("Seed \(seed):\n" + run.log.joined(separator: "\n"))
            }
        } catch let failure as SyncRun.Broken {
            Issue.record("""
            Seed \(seed) broke a rule at step \(failure.step): \(failure.rule)
            Replay with WALKIES_SYNC_SEED=\(seed). What happened:
            \(run.log.joined(separator: "\n"))
            """)
        }
    }
}

// MARK: The run

@MainActor
final class SyncRun {
    struct Broken: Error {
        var step: Int
        var rule: String
    }

    let seed: UInt64
    private var random: SeededRandom
    let clock = FakeClock()
    let server: AccountsServer
    let base: URL
    private(set) var log: [String] = []
    private var step = 0

    var phones: [RandomPhone] = []
    /// Every finished walk any phone has had, with the latest end and step count seen.
    private var knownWalks: [UUID: (endedAt: Date, steps: Int?)] = [:]
    private var placesMade = 0
    /// Places deleted on purpose, by account, with the phones they were deleted on.
    /// Places deleted on purpose, with the newest generation deleted (nil: whatever the
    /// account had, for a guest's place that the account hadn't numbered).
    private var deletedPlaces: [String: (user: String, phones: Set<String>, generation: Int?)] = [:]
    /// Places deleted at some point, so one can be added again.
    private var deletedIndexes: Set<Int> = []

    init(seed: UInt64) {
        self.seed = seed
        random = SeededRandom(seed: seed)
        server = AccountsServer(seed: seed)
        let root = ProcessInfo.processInfo.environment["WALKIES_TEST_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? URL.temporaryDirectory.appending(path: "WalkiesRandomSyncTests")
        base = root.appending(path: "seed-\(seed)-\(UUID().uuidString)")
        RandomSyncProtocol.servers[server.id] = server
    }

    func cleanUp() {
        for phone in phones { phone.kill() }
        RandomSyncProtocol.servers[server.id] = nil
        try? FileManager.default.removeItem(at: base)
    }

    func play(steps: Int) async throws {
        phones = [
            RandomPhone(name: "A", root: base.appending(path: "A"), user: "alice", guest: false),
            RandomPhone(name: "B", root: base.appending(path: "B"), user: "alice", guest: false),
            RandomPhone(name: "C", root: base.appending(path: "C"), user: "guest-c", guest: true),
        ]
        for phone in phones { await phone.launch(clock: clock, server: server) }

        for n in 1...steps {
            step = n
            clock.advance(by: 3600)
            try await takeAStep()
            await server.applyGuestDeletions()
            try await checkNothingSaysSavedThatIsnt()
            await noteWalks()
        }
        try await settle()
    }

    // MARK: Steps

    private func takeAStep() async throws {
        let phone = phones[random.below(phones.count)]
        let roll = random.below(100)
        switch roll {
        case 0..<22: await recordWalk(on: phone)
        case 22..<30: addPlace(on: phone)
        case 30..<34: deletePlace(on: phone)
        case 34..<46: deliverSteps(on: phone)
        case 46..<70: await sync(phone)
        case 70..<80: await killMidSync(phone)
        case 80..<85: await relaunch(phone)
        case 85..<90: await signOutIfSaved(phone)
        case 90..<93: await signIn(phone)
        case 93..<96: await reinstallAsGuest(phone)
        default: await guestSignsIn(phone)
        }
    }

    private func recordWalk(on phone: RandomPhone) async {
        guard let model = phone.model, model.activeWalk == nil else { return }
        // Through one of the places, or somewhere new.
        let x = model.cities.isEmpty || random.below(4) == 0
            ? Double(random.below(8)) * 2000 + Double(random.below(1500))
            : placeX(model.cities[random.below(model.cities.count)]) - 700 + Double(random.below(800))
        let y = Double(random.below(1200)) - 600
        model.startWalk()
        guard model.activeWalk != nil else { return }
        let fixes = 6 + random.below(10)
        for i in 0..<fixes {
            clock.advance(by: 30)
            model.tracker.onLocation?(location(x: x + Double(i) * 40, y: y, at: clock.now))
        }
        model.endWalk()
        await model.waitForHistory()
        say("\(phone.name) walked \(fixes) fixes at x \(Int(x))")
    }

    private func addPlace(on phone: RandomPhone) {
        guard let model = phone.model else { return }
        // Sometimes the same suburb again after it was deleted, on any phone.
        let again = deletedIndexes.filter { index in !model.cities.contains { $0.osmId == 9000 + index } }.sorted()
        let index: Int
        if !again.isEmpty, placesMade >= 6 || random.below(3) == 0 {
            index = again[random.below(again.count)]
        } else {
            guard placesMade < 6 else { return }
            placesMade += 1
            index = placesMade
        }
        let place = RandomPlaces.place(index)
        let city = CityBuilder.build(from: place, ways: [], walks: model.walks)
        // Added again since it was deleted, so the delete no longer covers it.
        deletedPlaces[city.id.uuidString] = nil
        model.add(city, selecting: false, builtFrom: model.walks)
        say("\(phone.name) added place \(index)\(deletedIndexes.contains(index) ? " again" : "")")
    }

    private func deletePlace(on phone: RandomPhone) {
        guard let model = phone.model, !model.cities.isEmpty else { return }
        let i = random.below(model.cities.count)
        let name = model.cities[i].name
        if let osmId = model.cities[i].osmId { deletedIndexes.insert(osmId - 9000) }
        // Whose data it is: a guest who's just signed in still has theirs until the next
        // sync hands it over.
        if let user = phone.store?.loadOwner() ?? phone.user {
            let id = model.cities[i].id
            let state = phone.store?.loadSyncState()
            // As SyncEngine.deleted: one added here deletes the generation it would have joined.
            let generation: Int? = state?.addedAnyway?.contains(id) == true ? nil
                : state?.addedPlaces?[id].map { $0 + 1 } ?? state?.placeGenerations?[id]
            // Another account's delete of the same suburb is a different place.
            var deleted: (user: String, phones: Set<String>, generation: Int?) = deletedPlaces[id.uuidString]
                .flatMap { $0.user == user ? $0 : nil } ?? (user, [], generation)
            deleted.phones.insert(phone.name)
            if let old = deleted.generation, let generation { deleted.generation = max(old, generation) } else { deleted.generation = nil }
            deletedPlaces[id.uuidString] = deleted
        }
        model.deleteCities(at: IndexSet(integer: i))
        say("\(phone.name) deleted \(name)")
    }

    private func deliverSteps(on phone: RandomPhone) {
        guard let count = phone.steps.deliverOne(using: &random) else { return }
        say("\(phone.name) step count came in: \(count.map(String.init) ?? "none")")
    }

    private func sync(_ phone: RandomPhone) async {
        guard let engine = phone.engine else { return }
        let faults = random.below(3) == 0 ? 0.2 : 0
        await server.setFaultRate(faults)
        // Half the time something happens on the phone while the sync's part way.
        if random.below(2) == 0 {
            await server.interleave(phone: phone.name, afterCalls: 1 + random.below(10)) { @MainActor [weak self] in
                await self?.somethingHappens(on: phone)
            }
        }
        await engine.sync()
        await server.setFaultRate(0)
        await server.interleave(phone: nil, afterCalls: 0, { _ = () })
        say("\(phone.name) synced (faults \(faults)): \(engine.status)")
    }

    /// One thing on the phone while its sync waits for the server.
    private func somethingHappens(on phone: RandomPhone) async {
        say("\(phone.name) mid-sync:")
        switch random.below(5) {
        case 0: await recordWalk(on: phone)
        case 1: addPlace(on: phone)
        case 2: deletePlace(on: phone)
        case 3: await guestSignsIn(phone)
        default: deliverSteps(on: phone)
        }
    }

    /// The app's killed while a sync is part way: one request never comes back, maybe
    /// after the server's done it, and the phone launches again from what's on disk.
    private func killMidSync(_ phone: RandomPhone) async {
        guard let engine = phone.engine, phone.user != nil else { return }
        let after = 1 + random.below(14)
        let applied = random.below(2) == 0
        await server.hang(phone: phone.name, afterCalls: after, applied: applied)
        let finished = Flag()
        let syncing = Task { await engine.sync(); finished.value = true }
        while !finished.value, await !server.isHung(phone.name) { await Task.yield() }
        await server.hang(phone: nil, afterCalls: 0, applied: false)
        if finished.value {
            await syncing.value
            say("\(phone.name) synced before it could be killed: \(engine.status)")
            return
        }
        // What it had written to disk stays; what it was waiting on never arrives.
        phone.store?.flush()
        phone.kill()
        await phone.launch(clock: clock, server: server)
        say("\(phone.name) killed after \(after) calls (\(applied ? "done" : "not done") on the server), relaunched")
    }

    private func relaunch(_ phone: RandomPhone) async {
        phone.store?.flush()
        phone.kill()
        await phone.launch(clock: clock, server: server)
        say("\(phone.name) relaunched")
    }

    /// Sign out wipes the phone, so the app warns while anything's waiting; this only
    /// goes ahead when it says everything's saved.
    private func signOutIfSaved(_ phone: RandomPhone) async {
        guard let engine = phone.engine, phone.user != nil, !phone.guest, engine.waiting == 0,
              engine.status == .idle, phone.model?.activeWalk == nil else { return }
        await engine.wipe()
        phone.user = nil
        say("\(phone.name) signed out")
    }

    private func signIn(_ phone: RandomPhone) async {
        guard phone.user == nil else { return }
        phone.user = "alice"
        phone.guest = false
        phone.engine?.schedule()
        say("\(phone.name) signed in")
    }

    /// The guest deletes the app and installs it again: the guest session survives in the
    /// Keychain, everything else on the phone is gone.
    private func reinstallAsGuest(_ phone: RandomPhone) async {
        // Only once everything's gone up: a reinstall loses anything that hadn't.
        guard phone.guest, let engine = phone.engine, engine.waiting == 0, engine.status == .idle,
              phone.model?.activeWalk == nil else { return }
        phone.store?.flush()
        phone.kill()
        try? FileManager.default.removeItem(at: phone.root)
        await phone.launch(clock: clock, server: server)
        say("\(phone.name) reinstalled, still the guest")
        // Often they sign in while the guest's walks are still coming back down.
        guard random.below(2) == 0, let engine = phone.engine else { return }
        await server.interleave(phone: phone.name, afterCalls: 1 + random.below(6)) { @MainActor [weak self] in
            await self?.guestSignsIn(phone)
        }
        await engine.sync()
        await server.interleave(phone: nil, afterCalls: 0, { _ = () })
        say("\(phone.name) synced: \(engine.status)")
    }

    /// The guest signs in with Apple or Google: from now on the phone is alice's, and the
    /// guest account goes once it says everything in it is here.
    private func guestSignsIn(_ phone: RandomPhone) async {
        guard phone.guest, let guest = phone.user else { return }
        phone.claimingGuest = guest
        phone.user = "alice"
        phone.guest = false
        guestsPlacesGoUp(phone)
        phone.engine?.schedule()
        say("\(phone.name) guest signed in as alice")
    }

    /// A guest's places go up to the account they sign in to whatever it deleted before,
    /// as if added again there.
    private func guestsPlacesGoUp(_ phone: RandomPhone) {
        for city in phone.model?.cities ?? [] { deletedPlaces[city.id.uuidString] = nil }
    }

    // MARK: Rules

    /// Whenever a phone that's signed in and not syncing says nothing's waiting, its walks
    /// and places are all in the account. Otherwise Sign out wipes something for good.
    private func checkNothingSaysSavedThatIsnt() async throws {
        for phone in phones { try await checkSaved(phone) }
    }

    private func checkSaved(_ phone: RandomPhone) async throws {
        guard let user = phone.user else { return }
        // The account first: a step count can come in while this waits, so the phone is
        // read after, all at once.
        let account = await server.account(user)
        guard let engine = phone.engine, let model = phone.model, phone.user == user,
              engine.status != .syncing, engine.waiting == 0, model.activeWalk == nil else { return }
        for walk in model.walks {
            guard let endedAt = walk.endedAt else { continue }
            guard let row = account.walks[walk.id.uuidString] else {
                throw Broken(step: step, rule: "\(phone.name) says nothing's waiting, but walk \(walk.id) isn't in \(user)'s account")
            }
            if row.endedAt < endedAt.ms {
                throw Broken(step: step, rule: "\(phone.name) says nothing's waiting, but \(user)'s account has an older copy of walk \(walk.id)")
            }
            if let steps = walk.steps, row.steps.map(Int.init) != steps {
                let state = phone.store?.loadSyncState()
                throw Broken(step: step, rule: "\(phone.name) says nothing's waiting, but \(user)'s account doesn't have walk \(walk.id)'s \(steps) steps (account has \(row.steps.map { String(Int($0)) } ?? "none"), marked sent \(state?.uploadedWalks.contains(walk.id) == true), status \(engine.status), counted \(engine.waiting), waiting now \(phone.whatsWaiting()))")
            }
        }
        let state = phone.store?.loadSyncState()
        for city in model.committedCities {
            // Deleted on another phone (maybe added again there since): this copy goes from
            // this one at its next sync.
            if let dead = account.deletedPlaces[city.id.uuidString], state?.addedPlaces?[city.id] == nil,
               state?.addedAnyway?.contains(city.id) != true,
               (state?.placeGenerations?[city.id] ?? 0) <= dead { continue }
            guard let row = account.places[city.id.uuidString] else {
                throw Broken(step: step, rule: "\(phone.name) says nothing's waiting, but place \(city.name) isn't in \(user)'s account")
            }
            if row.updatedAt < city.lastChanged.ms {
                throw Broken(step: step, rule: "\(phone.name) says nothing's waiting, but \(user)'s account has an older copy of place \(city.name) (\(Int(row.updatedAt)) < \(Int(city.lastChanged.ms)))")
            }
        }
    }

    /// Every finished walk any phone has had, so a walk that's lost later shows up at the end.
    private func noteWalks() async {
        for phone in phones {
            for walk in phone.model?.walks ?? [] {
                guard let endedAt = walk.endedAt else { continue }
                let known = knownWalks[walk.id]
                knownWalks[walk.id] = (max(endedAt, known?.endedAt ?? endedAt), walk.steps ?? known?.steps)
            }
        }
        for (_, account) in await server.allAccounts() {
            for (id, row) in account.walks {
                guard let uuid = UUID(uuidString: id) else { continue }
                let known = knownWalks[uuid]
                let endedAt = Date(timeIntervalSince1970: row.endedAt / 1000)
                knownWalks[uuid] = (max(endedAt, known?.endedAt ?? endedAt), row.steps.map(Int.init) ?? known?.steps)
            }
        }
    }

    /// Everyone's back, signed in as alice with no faults, and every step count has come
    /// in. A few rounds of syncing later, the account and every phone have everything.
    private func settle() async throws {
        step += 1
        say("Settling")
        for phone in phones {
            if phone.guest, let guest = phone.user {
                phone.claimingGuest = guest
                guestsPlacesGoUp(phone)
            }
            phone.user = "alice"
            phone.guest = false
        }
        // A phone that pulls a walk credits its places with it, which goes up next time,
        // so it takes a few rounds until a whole round sends the account nothing new.
        for _ in 0..<10 {
            let writesBefore = await server.writes
            for phone in phones { while phone.steps.deliverOne(using: &random) != nil {} }
            for phone in phones {
                if let model = phone.model { await model.waitForHistory() }
                await phone.engine?.sync()
                await server.applyGuestDeletions()
            }
            // What a pull brought in is credited to the places a moment after the sync.
            for phone in phones { if let model = phone.model { await model.waitForHistory() } }
            if await server.writes == writesBefore, phones.allSatisfy({ $0.engine?.waiting == 0 }) { break }
        }
        await noteWalks()
        let account = await server.account("alice")
        let accounts = await server.allAccounts()
        for (id, known) in knownWalks {
            guard let row = account.walks[id.uuidString] else {
                // A guest account that wasn't all on the phone when they signed in is kept, walks and all.
                if let kept = accounts.first(where: { $0.key != "alice" && $0.value.walks[id.uuidString] != nil }) {
                    say("walk \(id) stayed in \(kept.key)'s account")
                    continue
                }
                throw Broken(step: step, rule: "walk \(id) was lost: it's in nobody's account")
            }
            if row.endedAt < known.endedAt.ms {
                throw Broken(step: step, rule: "the account has a cut-short copy of walk \(id)")
            }
            if let steps = known.steps, row.steps.map(Int.init) != steps {
                throw Broken(step: step, rule: "the account lost walk \(id)'s \(steps) steps")
            }
        }
        // A place deleted on purpose stays deleted, from the account and all its phones.
        // Only the generation each phone had: one added again since on another phone stays.
        for (id, deleted) in deletedPlaces where deleted.user == "alice" {
            if let row = account.places[id], deleted.generation.map({ row.generation <= $0 }) ?? true {
                throw Broken(step: step, rule: "a place deleted on \(deleted.phones.sorted()) came back: it's in alice's account (place \(id.prefix(8)), deleted generation \(deleted.generation.map(String.init) ?? "any"), account has \(row.generation))")
            }
        }
        for phone in phones {
            guard let model = phone.model, let engine = phone.engine else { continue }
            if engine.status != .idle { throw Broken(step: step, rule: "\(phone.name) didn't finish syncing: \(engine.status)") }
            let walks = Set(model.walks.filter { $0.endedAt != nil }.map(\.id.uuidString))
            if walks != Set(account.walks.keys) {
                throw Broken(step: step, rule: "\(phone.name) has \(walks.count) walks, the account \(account.walks.count)")
            }
            for walk in model.walks {
                if let steps = account.walks[walk.id.uuidString]?.steps, walk.steps != Int(steps) {
                    throw Broken(step: step, rule: "\(phone.name) never got walk \(walk.id)'s steps")
                }
            }
            let places = Set(model.cities.map(\.id.uuidString))
            let missing = Set(account.places.keys).subtracting(places)
            let extra = places.subtracting(account.places.keys)
            if !missing.isEmpty || !extra.isEmpty {
                throw Broken(step: step, rule: "\(phone.name) has places \(places.sorted()), the account \(account.places.keys.sorted())")
            }
            if engine.waiting != 0 {
                throw Broken(step: step, rule: "\(phone.name) still has \(engine.waiting) waiting: \(phone.whatsWaiting())")
            }
        }
    }

    // MARK: Helpers

    private func say(_ line: String) { log.append("\(step). \(line)") }

    private func placeX(_ city: City) -> Double {
        let centre = RandomPlaces.grid.projection.project(city.boundary.centre)
        return centre.x - RandomPlaces.grid.projection.project(RandomPlaces.origin).x
    }

    private func location(x: Double, y: Double, at time: Date) -> CLLocation {
        let c = RandomPlaces.spot(x: x, y: y)
        return CLLocation(coordinate: c.cl, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                          course: 90, speed: 1.3, timestamp: time)
    }
}

// MARK: Phones

/// One phone: its folder stays across relaunches, the app on it is made again each launch.
@MainActor
final class RandomPhone {
    let name: String
    let root: URL
    var user: String?
    var guest: Bool
    /// The guest account this phone's data is moving from, until it's told it can go.
    var claimingGuest: String?
    private(set) var store: Store?
    private(set) var model: AppModel?
    private(set) var engine: SyncEngine?
    private(set) var steps = HeldSteps()
    /// Step queries from apps that were killed, left unanswered for good.
    private var unanswered: [HeldSteps] = []
    private var alive = Flag()

    init(name: String, root: URL, user: String?, guest: Bool) {
        self.name = name
        self.root = root
        self.user = user
        self.guest = guest
    }

    func launch(clock: FakeClock, server: AccountsServer) async {
        let alive = Flag(true)
        self.alive = alive
        steps = HeldSteps()
        let store = Store(root: root)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false, stepQuery: steps.count, now: { clock.now })
        await model.waitForHistory()
        model.lookUpSuburb = { _ in throw URLError(.notConnectedToInternet) }
        model.buildPlace = { place, walks in CityBuilder.build(from: place, ways: [], walks: walks) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RandomSyncProtocol.self]
        let session = URLSession(configuration: configuration)
        let name = name
        let engine = SyncEngine(
            model: model, store: store,
            isSignedIn: { [weak self] in alive.value && self?.user != nil },
            userId: { [weak self] in alive.value ? self?.user : nil },
            isGuest: { [weak self] in self?.guest ?? false },
            makeClient: { [weak self] in
                guard alive.value, self?.user != nil else { return nil }
                return ConvexClient(token: nil, session: session, freshToken: { @MainActor [weak self] in
                    guard alive.value, let user = self?.user else { return nil }
                    return "\(user)#\(name)#\(server.id)"
                })
            },
            guestClaimed: { [weak self] allOnPhone in
                guard alive.value, let self, let guest = self.claimingGuest else { return }
                self.claimingGuest = nil
                if allOnPhone { Task { await server.deleteAccount(guest) } }
            },
            // Scheduled syncs never run on their own: the run decides when phones sync.
            sleep: { _ in try await Task.sleep(for: .seconds(1_000_000)) })
        model.requestSync = { [weak engine] in engine?.schedule() }
        self.store = store
        self.model = model
        self.engine = engine
    }

    /// What the sync state says hasn't gone up, for a failure's message.
    func whatsWaiting() -> String {
        guard let store, let model else { return "" }
        let state = store.loadSyncState()
        var waiting: [String] = []
        for walk in model.walks where walk.endedAt != nil && !state.uploadedWalks.contains(walk.id) {
            waiting.append("walk \(walk.id) (steps \(walk.steps.map(String.init) ?? "nil"), pending \(walk.stepsPending == true))")
        }
        for city in model.cities where (state.uploadedPlaces[city.id] ?? .distantPast) < city.lastChanged {
            waiting.append("place \(city.name) changed \(city.lastChanged.ms), sent \(state.uploadedPlaces[city.id].map { String($0.ms) } ?? "never")")
        }
        for id in state.deletedPlaces ?? [] { waiting.append("delete of \(id)") }
        for key in model.foundStickers.keys where !state.uploadedSecrets.contains(key) { waiting.append("secret \(key)") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let ledger = (try? encoder.encode(model.ledger)).map { String(decoding: $0, as: UTF8.self) }
        if ledger != state.uploadedProgress { waiting.append("progress") }
        return waiting.joined(separator: ", ")
    }

    /// The app stops: nothing it had in flight can reach the account or the disk again.
    func kill() {
        alive.value = false
        unanswered.append(steps)
        model = nil
        engine = nil
        store = nil
    }
}

/// Step counts the phone asked for, held until the run says one comes in.
@MainActor
final class HeldSteps {
    private var waiting: [CheckedContinuation<Int?, Never>] = []

    func count(_ start: Date, _ end: Date) async -> Int? {
        await withCheckedContinuation { waiting.append($0) }
    }

    /// The count for one waiting walk, or nil when none is waiting.
    func deliverOne(using random: inout SeededRandom) -> Int?? {
        guard !waiting.isEmpty else { return nil }
        let reply = waiting.remove(at: random.below(waiting.count))
        let count: Int? = random.below(8) == 0 ? nil : 200 + random.below(5000)
        reply.resume(returning: count)
        return .some(count)
    }
}

@MainActor
final class FakeClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(by seconds: Double) { now = now.addingTimeInterval(seconds) }
}

final class Flag: @unchecked Sendable {
    var value: Bool
    init(_ value: Bool = false) { self.value = value }
}

nonisolated struct SeededRandom {
    private var state: UInt64
    /// The seed's mixed first, so seeds next to each other aren't the same run shifted by a step.
    init(seed: UInt64) {
        var z = seed &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        state = z ^ (z >> 31)
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(max(n, 1))) }
}

/// Square suburbs 2 km across, side by side going east.
enum RandomPlaces {
    static let grid = HexGrid.world
    static let origin = Coordinate(lat: -31.95, lon: 115.86)

    static func spot(x: Double, y: Double = 0) -> Coordinate {
        grid.projection.unproject(grid.projection.project(origin) + SIMD2(x, y))
    }

    static func place(_ index: Int) -> PlaceResult {
        let half = 900.0
        let centre = grid.projection.project(origin) + SIMD2(Double(index) * 2000, 0)
        let ring = [SIMD2(-half, -half), SIMD2(half, -half), SIMD2(half, half), SIMD2(-half, half), SIMD2(-half, -half)]
            .map { grid.projection.unproject(centre + $0) }
        return PlaceResult(id: 9000 + index, name: "Place \(index)", detail: "Tests", kind: "suburb",
                           boundary: Boundary(polygons: [GeoPolygon(outer: ring, holes: [])]), area: 4 * half * half,
                           osmId: 9000 + index)
    }
}

// MARK: The server

/// The account side of sync, with the real server's rules: each account is separate,
/// a walk's copy that ends earlier is ignored, a place keeps its newest copy. It can
/// fail requests at random and leave one hanging, as if the app was killed.
actor AccountsServer {
    struct WalkRow: Sendable { var endedAt: Double; var steps: Double?; var file: String }
    struct PlaceRow: Sendable { var generation: Int; var updatedAt: Double; var file: String }
    struct Account: Sendable {
        var walks: [String: WalkRow] = [:]
        var places: [String: PlaceRow] = [:]
        /// The newest generation of each place deleted on purpose, as in the deletedPlaces table.
        var deletedPlaces: [String: Int] = [:]
    }

    nonisolated let id = UUID().uuidString
    private var accounts: [String: Account] = [:]
    /// How many saves and deletes the server has taken, so the run can tell when syncing settles.
    private(set) var writes = 0
    private var files: [String: Data] = [:]
    private var random: SeededRandom
    private var faultRate = 0.0
    private var hangPhone: String?
    private var hangAfter = 0
    private var hangApplied = false
    private var hung: Set<String> = []
    private var held: [CheckedContinuation<Void, Never>] = []
    private var guestDeletions: [String] = []

    init(seed: UInt64) { random = SeededRandom(seed: seed ^ 0x5EED) }

    func account(_ user: String) -> Account { accounts[user] ?? Account() }
    func allAccounts() -> [String: Account] { accounts }
    func setFaultRate(_ rate: Double) { faultRate = rate }
    func isHung(_ phone: String) -> Bool { hung.contains(phone) }

    func hang(phone: String?, afterCalls: Int, applied: Bool) {
        hangPhone = phone
        hangAfter = afterCalls
        hangApplied = applied
        hung = []
    }

    private var interleavePhone: String?
    private var interleaveAfter = 0
    private var interleaved: (@Sendable () async -> Void)?

    /// Runs `action` once, while the phone's `afterCalls`th call waits for an answer.
    func interleave(phone: String?, afterCalls: Int, _ action: @escaping @Sendable () async -> Void) {
        interleavePhone = phone
        interleaveAfter = afterCalls
        interleaved = phone == nil ? nil : action
    }

    private func interleaveIfDue(_ phone: String?) async {
        guard let phone, phone == interleavePhone, let action = interleaved else { return }
        interleaveAfter -= 1
        guard interleaveAfter <= 0 else { return }
        interleaved = nil
        interleavePhone = nil
        await action()
    }

    /// The guest's sign-in says the guest account can go: it's deleted before the next step.
    func deleteAccount(_ user: String) { guestDeletions.append(user) }
    func applyGuestDeletions() {
        for user in guestDeletions { accounts[user] = nil }
        guestDeletions = []
    }

    private func shouldFail() -> Bool {
        faultRate > 0 && Double(random.below(1000)) / 1000 < faultRate
    }

    /// Leaves the request hanging for good once the killed phone has made enough calls.
    private func hangIfKilled(_ phone: String?, applied: Bool) async {
        guard let phone, phone == hangPhone, hangApplied == applied else { return }
        hangAfter -= 1
        guard hangAfter <= 0 else { return }
        hangPhone = nil
        hung.insert(phone)
        await withCheckedContinuation { held.append($0) }
    }

    func respond(_ request: URLRequest) async throws -> (Int, Data) {
        let url = request.url!
        let body = RandomSyncRequests.body(request)
        let auth = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
        let user = auth.map { String($0.split(separator: "#")[0]) }
        let parts = auth?.split(separator: "#").map(String.init) ?? []
        let phone = parts.count > 1 ? parts[1] : nil
        if url.host == "files.walkies.test" {
            // Downloads carry no token; only one phone syncs at a time, so it's that one's.
            await interleaveIfDue(interleavePhone)
            if shouldFail() { return (500, Data()) }
            guard let file = files[url.lastPathComponent] else { return (404, Data()) }
            return (200, file)
        }
        if url.path.hasPrefix("/upload") {
            if shouldFail() { return (503, Data()) }
            let id = UUID().uuidString
            files[id] = body
            return (200, Data(#"{"storageId":"\#(id)"}"#.utf8))
        }
        let call = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let path = call["path"] as! String
        let args = call["args"] as? [String: Any] ?? [:]
        guard let user else { return Self.error("Not signed in") }
        await interleaveIfDue(phone)
        await hangIfKilled(phone, applied: false)
        if shouldFail() { return (503, Data()) }
        var account = accounts[user] ?? Account()
        var value: Any = NSNull()
        if ["sync:saveWalk", "sync:savePlace", "sync:deletePlace", "sync:saveSecrets", "sync:saveProgress"].contains(path) { writes += 1 }
        switch path {
        case "teams:myTeams": value = [] as [String]
        case "sync:generateUploadUrl": value = "https://sync.walkies.test/upload/\(self.id)"
        case "sync:saveWalk":
            let id = args["clientId"] as! String
            let endedAt = args["endedAt"] as! Double
            if let existing = account.walks[id], endedAt < existing.endedAt { break }
            account.walks[id] = WalkRow(endedAt: endedAt, steps: args["steps"] as? Double, file: args["file"] as! String)
        case "sync:savePlace":
            let id = args["clientId"] as! String
            let updatedAt = args["updatedAt"] as! Double
            // As sync:savePlace: a new copy joins the live generation or starts the next one;
            // one of a deleted generation stays deleted.
            let dead = account.deletedPlaces[id] ?? -1
            let existing = account.places[id]
            let adopt = args["adopt"] as? Bool == true
            let first = (args["after"] as? Int).map { $0 + 1 } ?? dead + 1
            let generation = adopt ? max(existing?.generation ?? 0, first) : (args["generation"] as? Int ?? 0)
            if adopt && first <= dead || generation <= dead || generation < existing?.generation ?? 0 { break }
            if adopt { value = generation }
            if let existing, generation == existing.generation, updatedAt <= existing.updatedAt { break }
            account.places[id] = PlaceRow(generation: generation, updatedAt: updatedAt, file: args["file"] as! String)
        case "sync:deletePlace":
            let id = args["clientId"] as! String
            let generation = args["generation"] as? Int ?? account.places[id]?.generation ?? account.deletedPlaces[id] ?? 0
            account.deletedPlaces[id] = max(account.deletedPlaces[id] ?? -1, generation)
            value = generation
            // A generation added since this phone deleted it stays.
            if let row = account.places[id], row.generation <= generation { account.places[id] = nil }
        case "sync:snapshot":
            value = [
                "places": account.places.map { ["clientId": $0.key, "updatedAt": $0.value.updatedAt, "url": "https://files.walkies.test/\(self.id)/\($0.value.file)",
                                                "generation": $0.value.generation] },
                "walks": account.walks.map { walk in
                    var row: [String: Any] = ["clientId": walk.key, "url": NSNull()]
                    if let steps = walk.value.steps { row["steps"] = steps }
                    return row
                },
                "secrets": [] as [String],
                "deletedPlaces": account.deletedPlaces.map { ["clientId": $0.key, "generation": $0.value] },
            ] as [String: Any]
        case "sync:walkUrls":
            value = (args["clientIds"] as! [String]).compactMap { id in
                account.walks[id].map { ["clientId": id, "url": "https://files.walkies.test/\(self.id)/\($0.file)"] }
            }
        default: break
        }
        accounts[user] = account
        await hangIfKilled(phone, applied: true)
        return (200, try JSONSerialization.data(withJSONObject: ["status": "success", "value": value]))
    }

    private static func error(_ message: String) -> (Int, Data) {
        (200, try! JSONSerialization.data(withJSONObject: ["status": "error", "errorMessage": message]))
    }
}

private nonisolated final class RandomSyncProtocol: URLProtocol, @unchecked Sendable {
    /// Each run's server, so runs going at once can't cross: calls say which in their
    /// token, uploads and downloads in their path.
    nonisolated(unsafe) static var servers: [String: AccountsServer] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let server = Self.servers[RandomSyncRequests.run(of: request)]!
        let answering = Answering(self)
        Task { await answering.answer(from: server) }
    }

    /// The protocol, handed to the task that answers it. URLSession owns it until it's
    /// told the request finished, which only this does.
    private nonisolated final class Answering: @unchecked Sendable {
        let owner: RandomSyncProtocol
        init(_ owner: RandomSyncProtocol) { self.owner = owner }

        func answer(from server: AccountsServer) async {
            let request = owner.request
            do {
                let (status, data) = try await server.respond(request)
                owner.client?.urlProtocol(owner, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                owner.client?.urlProtocol(owner, didLoad: data)
                owner.client?.urlProtocolDidFinishLoading(owner)
            } catch { owner.client?.urlProtocol(owner, didFailWithError: error) }
        }
    }
    override func stopLoading() {}
}

/// Which run a request is for, and its body, read the same way for calls, uploads and downloads.
private nonisolated enum RandomSyncRequests {
    static func run(of request: URLRequest) -> String {
        if let auth = request.value(forHTTPHeaderField: "Authorization") {
            return String(auth.split(separator: "#").last ?? "")
        }
        return request.url!.pathComponents.dropFirst().first(where: { $0 != "upload" }) ?? ""
    }

    static func body(_ request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }
}
