import Foundation
import Observation
import os

/// What's already been sent to the server, so each thing only goes up once.
nonisolated struct SyncState: Codable, Sendable {
    var uploadedWalks: Set<UUID> = []
    /// The change time of the copy of each city last sent.
    var uploadedPlaces: [UUID: Date] = [:]
    var uploadedSecrets: Set<String> = []
    /// Canonical JSON of the last ledger accepted by the server. Optional for old saves.
    var uploadedProgress: String?
    /// Places deleted on this phone that the server may still have. Optional for old saves.
    var deletedPlaces: Set<UUID>?
    /// Which generation of each of those this phone deleted, so a delete that goes up
    /// late can't take the same suburb added again since. None for a place added here
    /// that never went up, or deleted on an older version: the account's current one.
    var deletedPlaceGenerations: [UUID: Int]?
    /// Which generation each place here is, as the account last said: one more each time
    /// it's added again after a delete. Missing is 0, the first. The account numbers them,
    /// not phone clocks, which can be wrong.
    var placeGenerations: [UUID: Int]?
    /// Places added on this phone that the account hasn't numbered yet, with the newest
    /// generation of each this phone knew was deleted then (-1 for none). They go up as
    /// the live generation, or the next one, unless it's been deleted again since.
    var addedPlaces: [UUID: Int]?
    /// Places that go up as new whatever was deleted: a guest's when they sign in, or one
    /// added again after a delete that didn't say which generation it took.
    var addedAnyway: Set<UUID>?
    /// The newest generation of each place the account says was deleted, as last heard.
    var deadGenerations: [UUID: Int]?
}

/// Keeps this phone and the account in step. The phone is the source of truth and
/// works offline; this pushes up anything new and pulls down anything missing
/// whenever there's a connection. Everything only ever grows, so there's nothing to
/// reconcile beyond adding, apart from places you delete, which are written down when
/// you delete them. A sync that fails halfway just carries on next time.
@Observable
final class SyncEngine {
    enum Status: Equatable {
        case idle
        case syncing
        case failed(String)
    }

    private(set) var status = Status.idle
    private(set) var lastSynced: Date? {
        didSet { UserDefaults.standard.set(lastSynced, forKey: "lastSynced") }
    }
    /// Walks, cities and secrets on this phone that the server hasn't got yet.
    private(set) var waiting = 0

    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let isSignedIn: () -> Bool
    @ObservationIgnored private let userId: () -> String?
    @ObservationIgnored private let isGuest: () -> Bool
    @ObservationIgnored private let makeClient: () async -> ConvexClient?
    /// A guest's data has just moved to the account they signed in with: true when all of
    /// the guest account's data is on this phone, so it can be deleted (Account.guestClaimed).
    @ObservationIgnored private let guestClaimed: (_ allOnPhone: Bool) -> Void
    @ObservationIgnored private let store: Store
    @ObservationIgnored private let sleep: (Duration) async throws -> Void
    @ObservationIgnored private var state: SyncState
    @ObservationIgnored private var scheduled: Task<Void, Never>?
    @ObservationIgnored private var current: Task<Void, Never>?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var pending = false
    @ObservationIgnored private var resetRevision = 0
    /// Whether a pull of this account has brought down everything in it, walks that
    /// wouldn't read included, since it became this phone's. Only then can a guest's
    /// account be deleted when they sign in (`guestClaimed`).
    @ObservationIgnored private var pulledEverything = false
    /// A guest's data has moved to the account that's signed in, and whether everything in
    /// the guest account was here. Told to `guestClaimed` once it's all gone up to the new
    /// account, so the guest's copy isn't deleted before there's another.
    @ObservationIgnored private var guestClaim: Bool?

    convenience init(model: AppModel, account: Account) {
        self.init(model: model, store: Store(), isSignedIn: { account.isSignedIn }, userId: { account.userId },
                  isGuest: { account.isGuest },
                  makeClient: { await account.client() },
                  guestClaimed: { account.guestClaimed(allOnPhone: $0) })
    }

    init(model: AppModel, store: Store, isSignedIn: @escaping () -> Bool, userId: @escaping () -> String? = { nil },
         isGuest: @escaping () -> Bool = { false },
         makeClient: @escaping () async -> ConvexClient?,
         guestClaimed: @escaping (_ allOnPhone: Bool) -> Void = { _ in },
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.model = model
        self.store = store
        self.isSignedIn = isSignedIn
        self.userId = userId
        self.isGuest = isGuest
        self.makeClient = makeClient
        self.guestClaimed = guestClaimed
        self.sleep = sleep
        state = store.loadSyncState()
        lastSynced = UserDefaults.standard.object(forKey: "lastSynced") as? Date
        model.placesDeleted = { [weak self] in self?.deleted(places: $0) }
        model.placesAdded = { [weak self] in self?.added(places: $0) }
        model.walksChanged = { [weak self] in self?.changed(walks: $0) }
        countWaiting()
    }

    /// Reads what was synced again, for when the app started before the phone's first
    /// unlock and couldn't.
    func reload() {
        state = store.loadSyncState()
        lastSynced = UserDefaults.standard.object(forKey: "lastSynced") as? Date
        countWaiting()
    }

    /// Syncs a moment from now. Several requests in a row become one sync.
    func schedule() {
        countWaiting()
        if running {
            pending = true
            return
        }
        scheduled?.cancel()
        scheduled = Task {
            try? await sleep(.seconds(2))
            guard !Task.isCancelled else { return }
            await sync()
        }
    }

    #if DEBUG
    /// Waits for a scheduled sync without replacing it with a direct sync in tests.
    func waitForScheduledSync() async { await scheduled?.value }
    #endif

    func sync() async {
        guard isSignedIn() else { return }
        if running {
            pending = true
            return
        }
        running = true
        let task = Task { await run() }
        current = task
        await task.value
    }

    private func run() async {
        let revision = resetRevision
        runningFor = userId()
        pending = false
        status = .syncing
        defer {
            running = false
            current = nil
            countWaiting()
            if pending {
                pending = false
                schedule()
            }
        }
        claimLocalData()
        guard let client = await makeClient() else {
            status = isSignedIn() ? .failed("Offline") : .idle
            return
        }
        do {
            // Refresh membership even when personal sync is temporarily unavailable.
            var personalError: Error?
            do {
                try check(revision)
                try await model.rebuildWorldGrid(using: client)
                try check(revision)
                await model.waitForHistory()
                try check(revision)
                try await push(client, revision: revision)
                if let allHere = guestClaim {
                    guestClaim = nil
                    guestClaimed(allHere)
                }
                try await pull(client, revision: revision)
            } catch { personalError = error }
            try await syncTeams(TeamsAPI(client: client), revision: revision)
            if let personalError { throw personalError }
            lastSynced = .now
            status = .idle
            // After the pull, so any place another phone already updated arrives first.
            model.refreshStreets()
            // A walk that's just gone up can start research for its place.
            model.refreshLore()
            await PushTokens.register(client, userId: userId())
        } catch is CancellationError {
            status = .idle
        } catch {
            status = .failed(error.localizedDescription)
        }
        // Places still waiting to be rebuilt show nothing on the map, so try again
        // soon rather than waiting for the next walk or launch.
        if model.worldGridResetPending, !pending {
            scheduled?.cancel()
            scheduled = Task {
                try? await sleep(.seconds(30))
                guard !Task.isCancelled else { return }
                await sync()
            }
        }
    }

    /// Forgets what was sent, for signing out.
    func reset() {
        resetRevision += 1
        scheduled?.cancel()
        pending = false
        state = SyncState()
        lastSynced = nil
        status = .idle
        countWaiting()
    }

    /// Stops any sync in flight, then clears this phone, for signing out. A sync
    /// that was running can't put anything back afterwards.
    func wipe() async {
        reset()
        current?.cancel()
        await current?.value
        model.wipeLocalData()
        reset()
        pulledEverything = false
        guestClaim = nil
    }

    /// Places deleted on this phone, so the next push deletes them from the account too.
    private func deleted(places ids: [UUID]) {
        var generations = state.deletedPlaceGenerations ?? [:]
        for id in ids {
            deleteEdits[id, default: 0] += 1
            let after = state.addedPlaces?.removeValue(forKey: id)
            let anyway = state.addedAnyway?.remove(id) != nil
            // Added again while an earlier delete waited to go up: the add never went up
            // (it waits for that delete), so that delete stands as it was.
            if state.deletedPlaces?.contains(id) == true, after != nil || anyway { continue }
            if anyway {
                // Added whatever was deleted, and never numbered: whatever the account has.
                generations[id] = nil
            } else if let after {
                // Added here and never numbered: the generation it would have joined, so a
                // delete that's sent again can't take one added after it on another phone.
                generations[id] = after + 1
            } else {
                // Nil for one this phone has never heard a generation for (from an older
                // version): whatever the account has.
                generations[id] = state.placeGenerations?[id]
            }
        }
        state.deletedPlaces = (state.deletedPlaces ?? []).union(ids)
        state.deletedPlaceGenerations = generations
        save()
        countWaiting()
    }

    /// Places added on this phone (by hand or by themselves), so they go up as new.
    private func added(places ids: [UUID]) {
        for id in ids { markAdded(id) }
        save()
    }

    private func markAdded(_ id: UUID) {
        let known = state.deadGenerations?[id] ?? -1
        if state.deletedPlaces?.contains(id) == true {
            // Deleted here first, and that delete goes up before this does.
            if let deleting = state.deletedPlaceGenerations?[id] {
                state.addedPlaces = (state.addedPlaces ?? [:]).merging([id: max(known, deleting)]) { _, new in new }
            } else {
                state.addedAnyway = (state.addedAnyway ?? []).union([id])
            }
        } else {
            state.addedPlaces = (state.addedPlaces ?? [:]).merging([id: known]) { _, new in new }
        }
    }

    private func isAdded(_ id: UUID) -> Bool {
        state.addedPlaces?[id] != nil || state.addedAnyway?.contains(id) == true
    }

    /// How many times each place has been deleted here since the app opened, so a reply
    /// that was on its way from before can't undo a newer delete.
    private var deleteEdits: [UUID: Int] = [:]

    /// How many times each walk has changed since the app opened, so an upload that was
    /// already on its way with the older copy isn't taken as the latest.
    private var walkEdits: [UUID: Int] = [:]

    /// Walks that changed after they went up (a place that added itself since counted
    /// their tiles), so they go up again. Saving a walk replaces its copy in the account.
    private func changed(walks ids: [UUID]) {
        for id in ids { walkEdits[id, default: 0] += 1 }
        state.uploadedWalks.subtract(ids)
        save()
        countWaiting()
    }

    /// This phone's data belongs to whoever it first synced for. Someone else signing in,
    /// say after a session ran out, starts from their own account instead. Anything the
    /// last account hadn't uploaded yet is lost here, but that's rare: their session
    /// would have to end with things still waiting.
    ///
    /// A guest's data is the exception: it only lives on this phone, so whoever signs in
    /// next (the guest signing in with Apple or Google, or starting a fresh guest account
    /// after theirs ran out) takes it over, and all of it goes up to their account. The
    /// owner only changes here, at the start of a sync, so it can't be caught half done.
    private func claimLocalData() {
        guard let user = userId() else { return }
        let owner = store.loadOwner()
        let guest = isGuest()
        guard owner != user else {
            if store.loadOwnerIsGuest() != guest { store.save(owner: user, guest: guest) }
            return
        }
        var claimedGuest = false
        if owner != nil {
            if store.loadOwnerIsGuest() {
                Self.log.info("A guest's data moving to the account that's signed in")
                claimedGuest = true
            } else {
                model.wipeLocalData()
            }
            state = SyncState()
            save()
            lastSynced = nil
            UserDefaults.standard.removeObject(forKey: "lastSynced")
        }
        // Places here go up as added now (a guest's, or ones made before the first sign-in),
        // so a delete the account had from before can't take them. Deletes made before
        // signing in were of places only on this phone, so they're not sent.
        let fresh = owner == nil && state.uploadedPlaces.isEmpty && state.uploadedWalks.isEmpty
        if fresh || claimedGuest {
            let ids = model.cities.map(\.id)
            state.addedAnyway = (state.addedAnyway ?? []).union(ids)
            for id in ids { state.addedPlaces?[id] = nil }
            if fresh {
                state.deletedPlaces = nil
                state.deletedPlaceGenerations = nil
            }
            save()
        }
        store.save(owner: user, guest: guest)
        // Nothing's in the new account yet, so Sign out warns until it's all gone up.
        countWaiting()
        // The guest account can go only if everything in it is here to go up to the new
        // one. After a reinstall the phone starts as the guest with nothing, and pulls it.
        // Only this claim's: someone else's data taking over drops an earlier one still waiting.
        guestClaim = claimedGuest ? pulledEverything : nil
        pulledEverything = false
    }

    /// Who the sync that's running started for. Someone else signing in meanwhile (a new
    /// guest after a session ran out, say) stops it, so their data never mixes with it.
    @ObservationIgnored private var runningFor: String?

    /// Whether the sync that started at `revision` can carry on: still signed in, as the
    /// same person, with no sign-out or reset since.
    private func stillCurrent(_ revision: Int) -> Bool {
        isSignedIn() && resetRevision == revision && userId() == runningFor
    }

    /// Throws when a sign-out, reset or someone else signing in has happened since the sync started.
    private func check(_ revision: Int) throws {
        guard stillCurrent(revision), !Task.isCancelled else { throw CancellationError() }
    }

    // MARK: Push

    private func push(_ client: ConvexClient, revision: Int) async throws {
        // Only places deleted on purpose. A place that's just missing, say from a file
        // that wouldn't load, must never be deleted from the account.
        for id in state.deletedPlaces ?? [] {
            let edits = deleteEdits[id]
            let generation = state.deletedPlaceGenerations?[id]
            // The account says which generation it deleted, so an add here after this knows.
            let deleted: Int? = try await client.mutation("sync:deletePlace", DeletePlaceArgs(clientId: id.uuidString, generation: generation))
            try check(revision)
            // Deleted again while this one was on its way: that delete still goes up.
            guard deleteEdits[id] == edits else { continue }
            let known = deleted ?? generation
            if let known { state.deadGenerations = (state.deadGenerations ?? [:]).merging([id: known], uniquingKeysWith: max) }
            state.deletedPlaces?.remove(id)
            state.deletedPlaceGenerations?[id] = nil
            // A copy still here (the app stopped before the file was saved without it) is
            // the one deleted, so it's turned away and dropped, never sent as new.
            state.placeGenerations?[id] = known
            state.uploadedPlaces[id] = nil
            save()
        }

        // Not the open walk's tiles: those go up once it closes.
        for city in model.committedCities {
            let changed = city.lastChanged
            // One added here always goes up, so the account numbers it.
            if let sent = state.uploadedPlaces[city.id], sent >= changed, !isAdded(city.id) { continue }
            // Its delete hasn't gone up yet (deleted again while the last one was on its way).
            if state.deletedPlaces?.contains(city.id) == true { continue }
            // As this copy is now: a delete or re-add while it uploads doesn't change what it is.
            // A copy that's never heard its generation (from an older version, or made before
            // this phone first synced) goes up as added, after the deletes this phone knows:
            // the live generation if there's been none since, turned away if there has.
            let unknown = !isAdded(city.id) && state.placeGenerations?[city.id] == nil
            let adopt = isAdded(city.id) || unknown
            let after = state.addedAnyway?.contains(city.id) == true ? nil
                : state.addedPlaces?[city.id] ?? (unknown ? state.deadGenerations?[city.id] ?? -1 : nil)
            let generation = state.placeGenerations?[city.id] ?? 0
            let edits = deleteEdits[city.id]
            let file = try await upload(JSONEncoder().encode(city), client)
            try check(revision)
            guard deleteEdits[city.id] == edits else { continue }
            let numbered: Int? = try await client.mutation("sync:savePlace", PlaceArgs(
                clientId: city.id.uuidString, name: city.name,
                createdAt: city.createdAt.ms, updatedAt: changed.ms, file: file,
                generation: adopt ? nil : generation, adopt: adopt ? true : nil, after: after
            ))
            try check(revision)
            // Deleted while it was going up: the delete's still to go, and a copy added
            // again since is still new.
            guard deleteEdits[city.id] == edits else { continue }
            if adopt {
                // Not numbered: deleted on another phone after this one last heard, so it's
                // that generation, and the pull drops it.
                let generation = numbered ?? (after ?? -1) + 1
                state.placeGenerations = (state.placeGenerations ?? [:]).merging([city.id: generation]) { _, new in new }
                state.addedPlaces?[city.id] = nil
                state.addedAnyway?.remove(city.id)
            }
            state.uploadedPlaces[city.id] = changed
            save()
        }

        for id in model.walks.map(\.id) where !state.uploadedWalks.contains(id) {
            // The walk as it is now, read with its edit count, not from the list as it was before
            // the uploads above: one that changed meanwhile mustn't go up as its older copy and be
            // marked sent.
            guard let walk = model.walks.first(where: { $0.id == id }), let endedAt = walk.endedAt else { continue }
            let edit = walkEdits[walk.id]
            let file = try await upload(JSONEncoder().encode(walk), client)
            try check(revision)
            let _: Nothing = try await client.mutation("sync:saveWalk", WalkArgs(
                clientId: walk.id.uuidString, startedAt: walk.startedAt.ms, endedAt: endedAt.ms,
                distance: walk.distance, newTiles: Double(walk.newTiles), steps: walk.steps.map(Double.init), file: file
            ))
            try check(revision)
            // Credited again while this copy was on its way up: the next push sends the new one.
            guard walkEdits[walk.id] == edit else { continue }
            state.uploadedWalks.insert(walk.id)
            save()
        }

        let secrets = model.foundStickers.filter { !state.uploadedSecrets.contains($0.key) }
        if !secrets.isEmpty {
            let _: Nothing = try await client.mutation("sync:saveSecrets", SecretsArgs(secrets: secrets.map { SecretArgs(secretId: $0.key, foundAt: $0.value.ms) }))
            try check(revision)
            state.uploadedSecrets.formUnion(secrets.keys)
            save()
        }
        // A rejected ledger must never hold secret uploads behind it.
        let progress = try progressJSON(model.ledger)
        if state.uploadedProgress != progress {
            let _: Nothing = try await client.mutation("sync:saveProgress", ProgressArgs(ledger: progress))
            try check(revision)
            state.uploadedProgress = progress
            save()
        }
    }

    private func upload(_ data: Data, _ client: ConvexClient) async throws -> String {
        let url: String = try await client.mutation("sync:generateUploadUrl")
        guard let url = URL(string: url) else { throw ConvexError.server("Bad upload URL") }
        return try await client.upload(data, to: url)
    }

    // MARK: Pull

    /// Downloads are applied a batch at a time, so one bad file can't hold back the
    /// rest and a pull that's cut short keeps what it got. The first batch carries the
    /// ledger, so ownership is merged before any level menu is prepared.
    private static let batchSize = 25

    private func pull(_ client: ConvexClient, revision: Int) async throws {
        let snapshot: Snapshot = try await client.query("sync:snapshot", ["walkUrls": false])
        try check(revision)
        dropPlacesDeletedElsewhere(snapshot)

        var progress = try snapshot.progress.map { try JSONDecoder().decode(Ledger.self, from: Data($0.utf8)) }
        var secrets = Dictionary(snapshot.secrets.map { ($0.secretId, Date(ms: $0.foundAt)) }, uniquingKeysWith: min)
        var batch = Batch()
        var failure: Error?
        // A place in the account that isn't here after all: it didn't download, or it
        // won't read on this version.
        var placesMissing = false

        func flush() async throws {
            try await apply(batch, progress: progress, secrets: secrets, revision: revision)
            batch = Batch()
            progress = nil
            secrets = [:]
        }

        for place in snapshot.places {
            guard let id = UUID(uuidString: place.clientId) else { continue }
            let remoteChanged = Date(ms: place.updatedAt)
            if let local = model.cities.first(where: { $0.id == id }) {
                if local.lastChanged >= remoteChanged { continue }
            } else if state.deletedPlaces?.contains(id) == true {
                continue
            }
            guard let url = place.url.flatMap(URL.init(string:)),
                  let city = try await fetch(City.self, from: url, client, revision: revision, failure: &failure) else {
                placesMissing = true
                continue
            }
            guard city.gridVersion == HexGrid.version else {
                failure = failure ?? ConvexError.server("The server still has places from the old grid.")
                continue
            }
            batch.cities.append(city)
            batch.generations[city.id] = place.generation ?? 0
            if batch.count >= Self.batchSize { try await flush() }
        }
        // Steps that came in on the phone that recorded a walk after this one downloaded it.
        // The walk itself isn't downloaded again: only its count is needed.
        let lateSteps = Dictionary(snapshot.walks.compactMap { remote in
            remote.steps.flatMap { steps in UUID(uuidString: remote.clientId).map { ($0, Int(steps)) } }
        }, uniquingKeysWith: { first, _ in first })
        model.fillInSteps(lateSteps)
        // Links only for the walks this phone hasn't got, so a sync doesn't sign one per walk.
        let have = Set(model.walks.map(\.id))
        let missing = snapshot.walks.map(\.clientId).filter { UUID(uuidString: $0).map { !have.contains($0) } ?? false }
        var links: [Snapshot.RemoteWalk] = []
        for start in stride(from: 0, to: missing.count, by: 100) {
            let chunk = Array(missing[start..<min(start + 100, missing.count)])
            links += try await client.query("sync:walkUrls", ["clientIds": chunk]) as [Snapshot.RemoteWalk]
            try check(revision)
        }
        var walksMissing = false
        for remote in links {
            guard let id = UUID(uuidString: remote.clientId), !have.contains(id) else { continue }
            guard let url = remote.url.flatMap(URL.init(string:)),
                  var walk = try await fetch(Walk.self, from: url, client, revision: revision, failure: &failure) else {
                walksMissing = true
                continue
            }
            if walk.gridVersion != HexGrid.version {
                walk.resetGridCoverage()
                batch.rebuiltWalks.insert(walk.id)
            }
            batch.walks.append(walk)
            if batch.count >= Self.batchSize { try await flush() }
        }
        try await flush()
        // Anything that didn't download is tried again next sync.
        if let failure { throw failure }
        pulledEverything = !placesMissing && !walksMissing
        // Places add themselves only once every place in the account is here, so one
        // can't be a second copy of a place that just didn't come down this time. One
        // that won't read keeps them waiting too, until a later sync can read it.
        guard !placesMissing else { return }
        model.pulledAccount()
    }

    /// Places deleted on another of the account's phones go from this one too, unless
    /// this copy is the same suburb added again since. Then every place takes the
    /// generation the account has it at.
    private func dropPlacesDeletedElsewhere(_ snapshot: Snapshot) {
        let dead = Dictionary((snapshot.deletedPlaces ?? []).compactMap { d in UUID(uuidString: d.clientId).map { ($0, d.generation) } },
                              uniquingKeysWith: max)
        state.deadGenerations = (state.deadGenerations ?? [:]).merging(dead, uniquingKeysWith: max)
        let live = Dictionary(snapshot.places.compactMap { p in UUID(uuidString: p.clientId).map { ($0, p.generation ?? 0) } },
                              uniquingKeysWith: max)
        let covered = model.cities.filter { city in
            guard !isAdded(city.id), let dead = dead[city.id] else { return false }
            // A copy from an older version never heard which generation it is: the live
            // one, if the place is still in the account.
            guard let generation = state.placeGenerations?[city.id] else { return live[city.id] == nil }
            return generation <= dead
        }.map(\.id)
        let gone = model.dropCities(covered, deletedInAccount: Set(dead.keys))
        if !gone.isEmpty {
            Self.log.info("Dropped \(gone.count) places deleted on another phone")
            // Gone from the file before sync says so: the app stopping between the two must
            // never leave the old copy here labelled as what the account has now.
            store.flush()
        }
        var generations = state.placeGenerations ?? [:]
        for id in gone {
            state.uploadedPlaces[id] = nil
            generations[id] = dead[id]
        }
        // The ones here only: one that downloads takes its generation as it's applied, so
        // the app stopping first can't label this phone's old copy as the new one.
        let here = Set(model.cities.map(\.id))
        for (id, generation) in live where here.contains(id) && !isAdded(id) {
            generations[id] = generation
        }
        state.placeGenerations = generations
        save()
    }

    private struct Batch {
        var cities: [City] = []
        /// The generation the account has each of those cities at.
        var generations: [UUID: Int] = [:]
        var walks: [Walk] = []
        var rebuiltWalks: Set<UUID> = []
        var count: Int { cities.count + walks.count }
    }

    private func apply(_ batch: Batch, progress: Ledger?, secrets: [String: Date], revision: Int) async throws {
        try check(revision)
        // The account's own copies, so down as sent before addRemote saves them and spends
        // a while replaying them: the app stopping there never sends this phone's copy back
        // over the account's.
        let pulled = batch.walks.map(\.id).filter { !batch.rebuiltWalks.contains($0) }
        if !pulled.isEmpty {
            state.uploadedWalks.formUnion(pulled)
            save()
        }
        // Which generation each place is, before it shows: one deleted while its walks are
        // still being replayed deletes that one.
        for (id, generation) in batch.generations where state.deletedPlaces?.contains(id) != true && !isAdded(id) {
            state.placeGenerations = (state.placeGenerations ?? [:]).merging([id: generation]) { _, new in new }
        }
        if !batch.generations.isEmpty { save() }
        // A place you delete while its newer copy is on its way down stays deleted.
        await model.addRemote(cities: batch.cities, walks: batch.walks, progress: progress, secrets: secrets,
                              isDeleted: { self.state.deletedPlaces?.contains($0) == true })
        try check(revision)
        for city in batch.cities where state.deletedPlaces?.contains(city.id) != true {
            state.uploadedPlaces[city.id] = max(state.uploadedPlaces[city.id] ?? .distantPast, city.lastChanged)
        }
        // A retained server walk can still contain old hexes. Replace its blob on
        // the next push, after addRemote has rebuilt coverage from the raw GPS.
        if !batch.rebuiltWalks.isEmpty { pending = true }
        if let progress { state.uploadedProgress = try progressJSON(progress) }
        state.uploadedSecrets.formUnion(secrets.keys)
        save()
    }

    /// Nil when the file wouldn't download, which is tried again next sync, or wouldn't
    /// read, which is skipped so it can't stop every pull after it.
    private func fetch<T: Decodable>(_ type: T.Type, from url: URL, _ client: ConvexClient, revision: Int, failure: inout Error?) async throws -> T? {
        let data: Data
        do {
            data = try await client.download(url)
        } catch {
            try check(revision)
            failure = failure ?? error
            return nil
        }
        try check(revision)
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            Self.log.error("Skipping \(url.lastPathComponent) from the account, it won't read: \(error)")
            return nil
        }
    }

    private func syncTeams(_ api: TeamsAPI, revision: Int) async throws {
        guard stillCurrent(revision) else { throw CancellationError() }
        let membershipRevision = model.teamMembershipRevision
        let memberships = try await api.list()
        guard stillCurrent(revision) else { throw CancellationError() }
        model.acceptTeamList(memberships, revision: membershipRevision)
    }

    private func progressJSON(_ ledger: Ledger) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(ledger), as: UTF8.self)
    }

    private func save() {
        store.save(syncState: state)
    }

    private func countWaiting() {
        // A guest's data that the next sync hands to whoever's just signed in: none of it is
        // in their account yet, so Sign out warns from the moment they sign in.
        let user = userId()
        let unclaimed = user != nil && store.loadOwner() != user && store.loadOwnerIsGuest()
        let state = unclaimed ? SyncState() : self.state
        let deletes = state.deletedPlaces?.count ?? 0
        waiting = deletes
            + model.walks.filter { $0.endedAt != nil && !state.uploadedWalks.contains($0.id) }.count
            + model.cities.filter { city in
                (state.uploadedPlaces[city.id] ?? .distantPast) < city.lastChanged
                    || state.addedPlaces?[city.id] != nil || state.addedAnyway?.contains(city.id) == true
            }.count
            + model.foundStickers.keys.filter { !state.uploadedSecrets.contains($0) }.count
            + ((try? progressJSON(model.ledger)) == state.uploadedProgress ? 0 : 1)
    }

    nonisolated private static let log = Logger(subsystem: "com.mikecann.walkies", category: "sync")
}

// MARK: Wire formats

private nonisolated struct PlaceArgs: Encodable {
    var gridVersion = HexGrid.version
    var clientId: String
    var name: String
    var createdAt: Double
    var updatedAt: Double
    var file: String
    var generation: Int?
    var adopt: Bool?
    var after: Int?
}

private nonisolated struct WalkArgs: Encodable {
    var gridVersion = HexGrid.version
    var clientId: String
    var startedAt: Double
    var endedAt: Double
    var distance: Double
    var newTiles: Double
    /// Left out when there's no count yet (or with step counting off).
    var steps: Double?
    var file: String
}

private nonisolated struct DeletePlaceArgs: Encodable {
    var gridVersion = HexGrid.version
    var clientId: String
    var generation: Int?
}

private nonisolated struct ProgressArgs: Encodable {
    var gridVersion = HexGrid.version
    var ledger: String
}

private nonisolated struct SecretsArgs: Encodable {
    var gridVersion = HexGrid.version
    var secrets: [SecretArgs]
}

private nonisolated struct SecretArgs: Encodable {
    var secretId: String
    var foundAt: Double
}

private nonisolated struct Snapshot: Decodable {
    struct RemoteWalk: Decodable { var clientId: String; var url: String?; var steps: Double? }
    struct RemotePlace: Decodable { var clientId: String; var updatedAt: Double; var url: String?; var generation: Int? }
    struct RemoteSecret: Decodable { var secretId: String; var foundAt: Double }
    struct RemoteDeletion: Decodable { var clientId: String; var generation: Int }

    var walks: [RemoteWalk]
    var places: [RemotePlace]
    var secrets: [RemoteSecret]
    var progress: String?
    /// Left out by servers from before deletes reached other phones.
    var deletedPlaces: [RemoteDeletion]?
}

nonisolated extension Date {
    /// Milliseconds since 1970, how Convex likes its times.
    var ms: Double { (timeIntervalSince1970 * 1000).rounded(.down) }

    init(ms: Double) {
        self.init(timeIntervalSince1970: ms / 1000)
    }
}
