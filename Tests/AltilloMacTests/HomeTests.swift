import AltilloHome
import AppKit
import Foundation
import Observation
import Synchronization
import Testing
@testable import Altillo

@MainActor
struct HomeTests {
    // MARK: Fixtures

    final class FakeHomeService: HomeService {
        var connection: HomeConnectionState = .connected(serverName: "Casa", version: "2026.10")
        var areas: [HomeArea] = [HomeArea(id: "living", name: "Living room"), HomeArea(id: "hall", name: "Hall")]
        var entities: [HomeEntityID: HomeEntity] = [:]
        var watched: Set<HomeEntityID> = []
        var performed: [HomeCommand] = []
        var failure: HomeServiceError?
        var resumes = 0
        var connectFailure: (HomeConnectionState, HomeServiceError)?
        var trusted: [String] = []
        var trustFailure: HomeServiceError?
        var lastConfig: HomeServerConfig?
        var disconnects: [Bool] = []
        private var continuations: [AsyncStream<HomeServiceEvent>.Continuation] = []

        func events() -> AsyncStream<HomeServiceEvent> {
            let (stream, continuation) = AsyncStream<HomeServiceEvent>.makeStream()
            continuations.append(continuation)
            return stream
        }

        func connect(_ config: HomeServerConfig, token: String) async throws {
            lastConfig = config
            if let (state, error) = connectFailure {
                connection = state
                throw error
            }
            connection = .connected(serverName: "Casa", version: "2026.10")
        }

        func resume(_ config: HomeServerConfig) { resumes += 1 }

        func trustCertificate(_ fingerprintSHA256: String) async throws -> HomeServerConfig {
            trusted.append(fingerprintSHA256)
            if let trustFailure { throw trustFailure }
            guard var config = lastConfig else { throw HomeServiceError("Nothing to trust.") }
            config.pinnedCertificateSHA256 = fingerprintSHA256
            connection = .connected(serverName: "Casa", version: "2026.10")
            return config
        }
        func disconnect(forget: Bool) { disconnects.append(forget) }
        func watch(_ ids: Set<HomeEntityID>) { watched = ids }
        func snapshot(camera: HomeEntityID) async throws -> Data { Data() }

        func perform(_ command: HomeCommand) async throws {
            performed.append(command)
            if let failure { throw failure }
        }

        func add(_ entity: HomeEntity) { entities[entity.id] = entity }
    }

    static let server = "srv"

    static func id(_ local: String) -> HomeEntityID {
        HomeEntityID(provider: "ha", serverID: server, localID: local)
    }

    static func light(_ local: String, on: Bool = false, area: String? = "living", technical: Bool = false) -> HomeEntity {
        HomeEntity(id: id(local), name: local, kind: .light, areaID: area, capabilities: [.toggle, .brightness],
                   isTechnical: technical,
                   state: HomeEntityState(raw: on ? "on" : "off", isOn: on, brightness: on ? 0.5 : nil))
    }

    static func sensor(_ local: String, deviceClass: String, open: Bool, since: Date) -> HomeEntity {
        HomeEntity(id: id(local), name: "Front door", kind: .binarySensor, deviceClass: deviceClass, areaID: "hall",
                   state: HomeEntityState(raw: open ? "on" : "off", isOn: open, lastChanged: since))
    }

    static func zone(_ people: String) -> HomeEntity {
        HomeEntity(id: id("zone.home"), name: "Home", kind: .other, isTechnical: true,
                   state: HomeEntityState(raw: people))
    }

    private func makeSettings() -> (AltilloSettings, UserDefaults) {
        TestDefaultsJanitor.purgeStale()
        let name = "me.badia.altillo.tests.home-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let settings = AltilloSettings(defaults: defaults)
        settings.homeServer = HomeServerConfig(serverID: Self.server, url: URL(string: "http://ha.local:8123")!)
        return (settings, defaults)
    }

    private func makeStore() -> (HomeStore, FakeHomeService, AltilloSettings) {
        let (settings, _) = makeSettings()
        let service = FakeHomeService()
        let store = HomeStore(service: service, settings: settings)
        return (store, service, settings)
    }

    /// Lets the store's command tasks run.
    private func settle(until condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: Module

    @Test func homeIsAnOptInSection() {
        let (settings, _) = makeSettings()
        #expect(NotchModule.home.isOptIn)
        #expect(!settings.isEnabled(.home))
        #expect(!NotchPreset.minimal.modules.contains(.home))
        #expect(NotchPreset.everything.modules.contains(.home))
    }

    @Test func connectsOnlyWhileTheSectionIsOn() {
        let (store, service, _) = makeStore()
        #expect(service.resumes == 0)
        store.setModuleEnabled(true)
        #expect(service.resumes == 1)
        store.setModuleEnabled(true)
        #expect(service.resumes == 1, "enabling twice doesn't reconnect")
        store.setModuleEnabled(false)
        #expect(service.disconnects == [false], "putting the section away closes the connection, keeping the token")
    }

    @Test func withoutAServerEnablingDoesNotConnect() {
        let (store, service, settings) = makeStore()
        settings.homeServer = nil
        store.setModuleEnabled(true)
        #expect(service.resumes == 0)
    }

    // MARK: Favourites

    @Test func favouritesPersistInTheirOrder() {
        let (settings, defaults) = makeSettings()
        let store = HomeStore(service: FakeHomeService(), settings: settings)
        let a = Self.id("light.a"), b = Self.id("light.b"), c = Self.id("light.c")
        store.setFavourite(a, true)
        store.setFavourite(b, true)
        store.setFavourite(c, true)
        store.setFavourite(b, true)
        store.moveFavourite(c, onto: a)
        #expect(store.favouriteIDs == [c, a, b])
        store.setFavourite(a, false)
        let reloaded = AltilloSettings(defaults: defaults)
        #expect(reloaded.homeFavourites == [c.rawValue, b.rawValue])
        #expect(reloaded.homeServer?.serverID == Self.server)
    }

    @Test func dangerousAndUnsupportedEntitiesAreNeverFavourites() {
        let lock = HomeEntity(id: Self.id("lock.door"), name: "Lock", kind: .lock, isDangerous: true,
                              state: HomeEntityState(raw: "locked"))
        let garage = HomeEntity(id: Self.id("cover.garage"), name: "Garage", kind: .cover, isDangerous: true,
                                state: HomeEntityState(raw: "closed"))
        #expect(!HomeStore.canFavourite(lock))
        #expect(!HomeStore.canFavourite(garage))
        #expect(HomeStore.canFavourite(Self.light("light.a")))
    }

    @Test func suggestionsSkipTechnicalAndRoomlessAndStopAtEight() {
        let (store, service, _) = makeStore()
        for index in 0..<12 { service.add(Self.light("light.l\(index)", area: index.isMultiple(of: 2) ? "living" : "hall")) }
        service.add(Self.light("light.helper", technical: true))
        service.add(Self.light("light.nowhere", area: nil))
        let suggested = store.suggestedFavourites()
        #expect(suggested.count == HomeStore.suggestionLimit)
        #expect(!suggested.contains(Self.id("light.helper")))
        #expect(!suggested.contains(Self.id("light.nowhere")))
        // Rooms take turns.
        #expect(service.entities[suggested[0]]?.areaID != service.entities[suggested[1]]?.areaID)
    }

    // MARK: Layout (docs/casa-v2.md)

    static func entity(_ local: String, _ kind: HomeEntityKind, area: String? = "living", name: String? = nil,
                       technical: Bool = false, dangerous: Bool = false) -> HomeEntity {
        HomeEntity(id: id(local), name: name ?? local, kind: kind, areaID: area, isDangerous: dangerous,
                   isTechnical: technical, state: HomeEntityState(raw: "off", isOn: false))
    }

    @Test func h1FavouritesMigrateIntoTheLayoutOnce() throws {
        TestDefaultsJanitor.purgeStale()
        let name = "me.badia.altillo.tests.home-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let a = Self.id("light.a"), b = Self.id("light.b")
        defaults.set([a.rawValue, "garbage", b.rawValue], forKey: "homeFavourites")
        let settings = AltilloSettings(defaults: defaults)
        #expect(settings.homeLayout.favouriteEntities == [a, b])
        #expect(settings.homeFavourites == [a.rawValue, b.rawValue])
        #expect(defaults.object(forKey: "homeFavourites") == nil, "the H1 key is gone after migrating")
        #expect(defaults.data(forKey: "homeLayout") != nil)
        #expect(!settings.homeDidAutoSuggest)

        // A later launch reads the layout, even if an old build wrote the H1 key again.
        settings.homeLayout.update(a) { $0.name = "Lamp" }
        defaults.set([b.rawValue], forKey: "homeFavourites")
        let reloaded = AltilloSettings(defaults: defaults)
        #expect(reloaded.homeLayout.favouriteEntities == [a, b])
        #expect(reloaded.homeLayout.tile(for: a)?.name == "Lamp")
    }

    @Test func theFavouritesShimKeepsOverrides() {
        let (settings, defaults) = makeSettings()
        let a = Self.id("light.a"), b = Self.id("light.b"), c = Self.id("light.c")
        settings.homeFavourites = [a.rawValue, b.rawValue]
        settings.homeLayout.update(b) { $0.symbol = "lamp.desk.fill"; $0.size = .wide; $0.isHidden = true }
        settings.homeFavourites = [c.rawValue, b.rawValue, "nope"]
        #expect(settings.homeFavourites == [c.rawValue, b.rawValue])
        let tile = settings.homeLayout.tile(for: b)
        #expect(tile?.symbol == "lamp.desk.fill")
        #expect(tile?.size == .wide)
        #expect(tile?.isHidden == true)
        #expect(AltilloSettings(defaults: defaults).homeLayout == settings.homeLayout)
    }

    @Test func tileOverridesPersistAndResolve() {
        let (settings, defaults) = makeSettings()
        let service = FakeHomeService()
        let store = HomeStore(service: service, settings: settings)
        let lamp = Self.light("light.lamp"), desk = Self.light("light.desk")
        let lock = Self.entity("lock.door", .lock, dangerous: true)
        [lamp, desk, lock].forEach(service.add)
        store.addFavourite(lamp.id)
        store.addFavourite(desk.id)
        store.addFavourite(lock.id)
        store.addFavourite(Self.id("light.gone"))
        store.rename(lamp.id, to: "  Reading lamp ")
        store.setSymbol(lamp.id, "lamp.floor.fill")
        store.setSize(lamp.id, .wide)
        store.setHidden(desk.id, true)
        let tiles = store.tiles(onPage: nil)
        #expect(tiles.map(\.id) == [lamp.id], "hidden, dangerous and unknown entities are skipped")
        #expect(tiles.first?.name == "Reading lamp")
        #expect(tiles.first?.symbol == "lamp.floor.fill")
        #expect(tiles.first?.size == .wide)
        #expect(store.favourites.map(\.id) == [lamp.id])
        #expect(store.favouriteIDs.count == 4, "hidden tiles stay in Favourites")
        store.rename(lamp.id, to: "light.lamp")
        #expect(store.tile(for: lamp.id)?.name == nil, "the entity's own name clears the override")
        store.rename(lamp.id, to: "Lamp")

        let reloaded = AltilloSettings(defaults: defaults).homeLayout
        #expect(reloaded.tile(for: lamp.id)?.name == "Lamp")
        #expect(reloaded.tile(for: lamp.id)?.size == .wide)
        #expect(reloaded.tile(for: desk.id)?.isHidden == true)

        store.moveTile(from: desk.id, to: lamp.id)
        #expect(store.favouriteIDs.prefix(2) == [desk.id, lamp.id])
        store.removeFavourite(lamp.id)
        #expect(!store.isFavourite(lamp.id))
        store.addFavourite(lamp.id)
        #expect(store.tile(for: lamp.id)?.name == nil, "removing drops the overrides")
    }

    @Test func areasListWhatsWorthATileFavouritesFirst() {
        let (store, service, _) = makeStore()
        service.add(Self.entity("light.b", .light, name: "B lamp"))
        service.add(Self.entity("light.a", .light, name: "A lamp"))
        service.add(Self.entity("cover.blind", .cover))
        service.add(Self.entity("switch.plug", .switchable))
        service.add(Self.entity("fan.fan", .fan))
        service.add(Self.entity("scene.movie", .scene))
        service.add(Self.entity("script.night", .script))
        service.add(Self.entity("sensor.temp", .sensor))
        service.add(Self.entity("light.helper", .light, technical: true))
        service.add(Self.entity("cover.garage", .cover, dangerous: true))
        service.add(Self.entity("light.hall", .light, area: "hall"))
        store.addFavourite(Self.id("scene.movie"))
        store.addFavourite(Self.id("sensor.temp"))
        #expect(store.entities(inArea: "living").map(\.id.localID) == [
            "scene.movie", "sensor.temp", "light.a", "light.b", "cover.blind", "switch.plug", "fan.fan", "script.night",
        ])
        #expect(store.tiles(inArea: "hall").map(\.id) == [Self.id("light.hall")])
    }

    @Test func exploringAnAreaWatchesItsEntitiesCappedAndOnlyWhenChanged() {
        final class CountingService: HomeService {
            let base = FakeHomeService()
            var watchCalls = 0
            var connection: HomeConnectionState { base.connection }
            var areas: [HomeArea] { base.areas }
            var entities: [HomeEntityID: HomeEntity] { base.entities }
            func events() -> AsyncStream<HomeServiceEvent> { base.events() }
            func connect(_ config: HomeServerConfig, token: String) async throws {}
            func resume(_ config: HomeServerConfig) {}
            func trustCertificate(_ fingerprintSHA256: String) async throws -> HomeServerConfig { throw HomeServiceError("") }
            func disconnect(forget: Bool) {}
            func watch(_ ids: Set<HomeEntityID>) { watchCalls += 1; base.watched = ids }
            func perform(_ command: HomeCommand) async throws {}
            func snapshot(camera: HomeEntityID) async throws -> Data { Data() }
        }
        let (settings, _) = makeSettings()
        settings.homeDidAutoSuggest = true
        let service = CountingService()
        for index in 0..<50 { service.base.add(Self.light("light.l\(String(format: "%02d", index))")) }
        service.base.add(Self.light("light.hall", area: "hall"))
        let store = HomeStore(service: service, settings: settings)
        store.addFavourite(Self.id("light.hall"))
        store.setModuleEnabled(true)
        let calls = service.watchCalls
        #expect(service.base.watched.contains(Self.id("light.hall")))

        store.watchArea("living")
        #expect(store.selectedArea == "living")
        let living = service.base.watched.filter { $0.localID.hasPrefix("light.l") }
        #expect(living.count == HomeStore.areaWatchLimit)
        #expect(service.watchCalls == calls + 1)

        store.watchArea("living")
        store.handle(.catalogChanged)
        #expect(service.watchCalls == calls + 1, "same set: no resubscription")

        store.watchArea("hall")
        #expect(service.watchCalls == calls + 2)
        #expect(!service.base.watched.contains(Self.id("light.l00")))
        #expect(service.watchCalls == calls + 2)
        store.watchArea(nil)
        #expect(service.watchCalls == calls + 2, "the hall's light is a favourite: nothing changed")
        #expect(service.base.watched.contains(Self.id("light.hall")))

        store.watchArea("living")
        store.setModuleEnabled(false)
        #expect(store.selectedArea == nil, "closing the section stops exploring")
    }

    @Test func suggestionsPutLightsFirstOnePerAreaThenBlindsAndSwitches() {
        let (store, service, _) = makeStore()
        service.areas = [HomeArea(id: "living", name: "Living"), HomeArea(id: "hall", name: "Hall"),
                         HomeArea(id: "office", name: "Office")]
        for index in 0..<3 { service.add(Self.light("light.living\(index)", area: "living")) }
        service.add(Self.light("light.hall", area: "hall"))
        service.add(Self.entity("cover.office", .cover, area: "office"))
        service.add(Self.entity("switch.office", .switchable, area: "office"))
        service.add(Self.entity("cover.garage", .cover, area: "hall", dangerous: true))
        service.add(Self.entity("scene.living", .scene, area: "living"))
        service.add(Self.entity("script.living", .script, area: "living"))
        let picked = store.suggestedFavourites().map(\.localID)
        #expect(picked == ["light.living0", "light.hall", "light.living1", "light.living2",
                           "cover.office", "switch.office", "scene.living"])
    }

    @Test func suggestionsRunOnTheirOwnOnceOnFirstConnect() {
        let (store, service, settings) = makeStore()
        service.add(Self.light("light.a"))
        service.add(Self.light("light.b", area: "hall"))
        store.setModuleEnabled(true)
        store.handle(.connectionChanged)
        #expect(settings.homeDidAutoSuggest)
        #expect(store.favouriteIDs == [Self.id("light.a"), Self.id("light.b")])
        #expect(store.didAutoSuggest)
        #expect(store.autoSuggestedCount == 2)
        #expect(service.watched.isSuperset(of: [Self.id("light.a"), Self.id("light.b")]))
        store.dismissAutoSuggestHint()
        #expect(!store.didAutoSuggest)

        // Emptied by the user: never refilled on its own.
        store.removeFavourite(Self.id("light.a"))
        store.removeFavourite(Self.id("light.b"))
        store.handle(.connectionChanged)
        store.handle(.catalogChanged)
        #expect(store.favouriteIDs.isEmpty)
    }

    @Test func suggestionsDontRunForExistingFavouritesOrWithoutACatalogue() {
        let (store, service, settings) = makeStore()
        store.setModuleEnabled(true)
        store.handle(.connectionChanged)
        #expect(!settings.homeDidAutoSuggest, "nothing loaded yet: wait for the catalogue")

        service.connection = .unreachable(reason: "Away.")
        service.add(Self.light("light.a"))
        store.handle(.catalogChanged)
        #expect(!settings.homeDidAutoSuggest, "not connected")

        service.connection = .connected(serverName: "Casa", version: "2026.10")
        settings.homeFavourites = [Self.id("light.z").rawValue]
        store.handle(.connectionChanged)
        #expect(settings.homeDidAutoSuggest)
        #expect(store.favouriteIDs == [Self.id("light.z")], "an H1 user's favourites are left alone")
        #expect(!store.didAutoSuggest)
    }

    @Test func layoutMetricsFollowTheSpec() {
        let seven = HomeStore.layoutMetrics(count: 7, availableHeight: 168)
        #expect((seven.columns, seven.rows, seven.tileHeight, seven.scrolls) == (4, 2, 84, false))
        let three = HomeStore.layoutMetrics(count: 3, availableHeight: 300)
        #expect((three.columns, three.rows, three.tileHeight) == (3, 1, 88))
        let nine = HomeStore.layoutMetrics(count: 9, availableHeight: 168)
        #expect((nine.columns, nine.rows, nine.tileHeight, nine.scrolls) == (4, 3, 64, true))
        let wide = HomeStore.layoutMetrics(sizes: [.wide, .wide, .small], availableHeight: 168)
        #expect((wide.columns, wide.rows) == (3, 2), "two wides don't fit in three columns")
    }

    // MARK: Watching

    @Test func watchesFavouritesDoorbellZoneAndDoors() {
        let (store, service, settings) = makeStore()
        let now = Date.now
        service.add(Self.light("light.a"))
        service.add(Self.light("light.b"))
        service.add(Self.sensor("binary_sensor.front", deviceClass: "door", open: false, since: now))
        service.add(Self.sensor("binary_sensor.garage", deviceClass: "garage_door", open: false, since: now))
        service.add(Self.sensor("binary_sensor.window", deviceClass: "window", open: false, since: now))
        service.add(Self.zone("1"))
        settings.homeFavourites = [Self.id("light.a").rawValue]
        settings.homeDoorbellTrigger = Self.id("event.bell").rawValue
        store.setModuleEnabled(true)
        // Garages always; doors and windows only as favourites.
        #expect(service.watched == [Self.id("light.a"), Self.id("event.bell"), Self.id("zone.home"),
                                    Self.id("binary_sensor.garage")])

        // Everybody left: every light is watched, to count the ones left on.
        service.entities[Self.id("zone.home")] = Self.zone("0")
        store.handle(.statesChanged([Self.id("zone.home")]))
        #expect(service.watched.contains(Self.id("light.b")))

        store.setFavourite(Self.id("binary_sensor.window"), true)
        #expect(service.watched.contains(Self.id("binary_sensor.window")))
    }

    // MARK: Optimistic tiles

    @Test func aClickFlipsTheTileAtOnceAndStaysPendingUntilTheServerSpeaks() async {
        let (store, service, _) = makeStore()
        let light = Self.light("light.a")
        service.add(light)
        store.activate(light)
        #expect(store.state(of: light).isOn == true)
        #expect(store.isPending(light.id))
        await settle { !service.performed.isEmpty }
        #expect(service.performed == [.turnOn(light.id)])
        #expect(store.isPending(light.id), "still pending: no state from the server yet")
        service.entities[light.id] = Self.light("light.a", on: true)
        store.handle(.statesChanged([light.id]))
        #expect(!store.isPending(light.id))
        #expect(store.state(of: light).isOn == false, "the store now reads the service's state")
        #expect(store.state(of: service.entities[light.id]!).isOn == true)
    }

    @Test func aFailedCommandRevertsAndSaysWhy() async {
        let (store, service, _) = makeStore()
        store.problemDuration = .seconds(60)
        let light = Self.light("light.a")
        service.add(light)
        service.failure = HomeServiceError("The bulb is offline.")
        store.activate(light)
        #expect(store.state(of: light).isOn == true)
        await settle { store.problems[light.id] != nil }
        #expect(store.problems[light.id] == "The bulb is offline.")
        #expect(!store.isPending(light.id))
        #expect(store.state(of: light).isOn == false)
    }

    @Test func dragsAreThrottledAndAlwaysSendTheFinalValue() async {
        let (store, service, _) = makeStore()
        store.throttle = .seconds(60)
        let light = Self.light("light.a", on: true)
        service.add(light)
        store.drag(light, to: 0.2, final: false)
        store.drag(light, to: 0.4, final: false)
        store.drag(light, to: 0.6, final: false)
        #expect(store.state(of: light).brightness == 0.6)
        store.drag(light, to: 0.7, final: true)
        await settle { service.performed.count >= 2 }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(service.performed == [.setBrightness(light.id, 0.2), .setBrightness(light.id, 0.7)])
    }

    @Test func coversOpenWhenClosedAndCloseWhenOpen() async {
        let (store, service, _) = makeStore()
        let blind = HomeEntity(id: Self.id("cover.blind"), name: "Blind", kind: .cover,
                               capabilities: [.openClose, .position], state: HomeEntityState(raw: "open", position: 0.4))
        service.add(blind)
        store.activate(blind)
        #expect(store.state(of: blind).raw == "closing")
        await settle { !service.performed.isEmpty }
        #expect(service.performed == [.close(blind.id)])
    }

    // MARK: Ear

    @Test func aDoorOpenPastTenMinutesTalksInTheEar() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let door = Self.sensor("binary_sensor.front", deviceClass: "door", open: true, since: now.addingTimeInterval(-12 * 60))
        let entities = [door.id: door]
        #expect(HomeEarLogic.status(entities: entities, watched: [door.id], zone: nil, now: now).signal
            == .leftOpen(name: "Front door", deviceClass: "door", minutes: 12))
        // Not watched: not mentioned.
        #expect(HomeEarLogic.status(entities: entities, watched: [], zone: nil, now: now).signal == nil)
        // Next words: the next minute.
        #expect(HomeEarLogic.status(entities: entities, watched: [door.id], now: now).nextChange
            == door.state.lastChanged!.addingTimeInterval(13 * 60))
    }

    @Test func aDoorOpenUnderTenMinutesWaitsWithOneTimer() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let since = now.addingTimeInterval(-4 * 60)
        let door = Self.sensor("binary_sensor.front", deviceClass: "door", open: true, since: since)
        let closed = Self.sensor("binary_sensor.back", deviceClass: "door", open: false, since: since)
        let entities = [door.id: door, closed.id: closed]
        #expect(HomeEarLogic.status(entities: entities, watched: [door.id, closed.id], zone: nil, now: now).signal == nil)
        #expect(HomeEarLogic.status(entities: entities, watched: [door.id, closed.id], now: now).nextChange
            == since.addingTimeInterval(HomeEarLogic.openThreshold))
        #expect(HomeEarLogic.status(entities: [closed.id: closed], watched: [closed.id], now: now).nextChange == nil,
                "nothing open: no timer at all")
    }

    @Test func sensorUpdatesOnlyInvalidateTheEarWhenItsMessageChanges() {
        let (store, service, settings) = makeStore()
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let door = Self.sensor("binary_sensor.front", deviceClass: "door", open: true, since: start - 720)
        let light = Self.light("light.a")
        service.add(door)
        service.add(light)
        settings.leftEar = .automatic
        settings.homeFavourites = [door.id.rawValue, light.id.rawValue]
        store.now = { start }
        store.setModuleEnabled(true)
        defer { store.setModuleEnabled(false) }
        #expect(store.contextualSignal != nil)
        let changed = Mutex(false)
        withObservationTracking {
            _ = store.contextualSignal
        } onChange: {
            changed.withLock { $0 = true }
        }
        store.now = { start + 10 }
        service.add(Self.light("light.a", on: true))
        store.handle(.statesChanged([light.id]))
        #expect(!changed.withLock { $0 })
        store.now = { start + 60 }
        store.scheduleEar()
        #expect(changed.withLock { $0 })
        #expect(store.contextualSignal == .leftOpen(name: "Front door", deviceClass: "door", minutes: 13))
        store.setFavourite(door.id, false)
        #expect(store.contextualSignal == nil)
        #expect(!store.hasScheduledEar)
    }

    @Test func storeSchedulesTheEarTimerOnlyWhileADoorIsOpen() {
        let (store, service, settings) = makeStore()
        let door = Self.sensor("binary_sensor.front", deviceClass: "door", open: false, since: .now)
        service.add(door)
        settings.homeFavourites = [door.id.rawValue]
        store.setModuleEnabled(true)
        #expect(!store.hasScheduledEar)
        service.entities[door.id] = Self.sensor("binary_sensor.front", deviceClass: "door", open: true, since: .now)
        store.handle(.statesChanged([door.id]))
        #expect(store.hasScheduledEar)
        #expect(store.contextualSignal == nil, "just opened: nothing to say yet")
    }

    @Test func lightsLeftOnWhileNobodyIsHome() {
        let zone = Self.zone("0")
        let on1 = Self.light("light.a", on: true), on2 = Self.light("light.b", on: true)
        let off = Self.light("light.c"), helper = Self.light("light.helper", on: true, technical: true)
        var entities = [zone.id: zone, on1.id: on1, on2.id: on2, off.id: off, helper.id: helper]
        #expect(HomeEarLogic.status(entities: entities, watched: [], zone: zone.id, now: .now).signal == .lightsOnWhileAway(count: 2))
        entities[zone.id] = Self.zone("1")
        #expect(HomeEarLogic.status(entities: entities, watched: [], zone: zone.id, now: .now).signal == nil)
        #expect(HomeEarLogic.sentence(.lightsOnWhileAway(count: 3)) == "3 lights on")
    }

    @Test func homeRanksBelowAgentsAndImminentEventsButAboveMusic() {
        let now = Date.now
        let inputs = NotchActivityInputs(
            agentRequest: AgentRequestSignal(agentName: "Claude", project: nil),
            nextEvent: nil,
            playback: PlaybackSignal(title: "Song", artist: "A", appName: "Music"),
            usage: nil,
            timer: nil,
            home: .lightsOnWhileAway(count: 3)
        )
        let all: Set<NotchModule> = [.agents, .nowPlaying, .home]
        let activities = NotchActivityLogic.resolveAll(inputs, enabled: all, now: now)
        #expect(activities.count == 3)
        #expect(activities[0].module == .agents)
        #expect(activities[1] == .home(.lightsOnWhileAway(count: 3)))
        #expect(activities[2].module == .nowPlaying)
        // The section off: the house says nothing.
        #expect(!NotchActivityLogic.resolveAll(inputs, enabled: [.agents, .nowPlaying], now: now)
            .contains(.home(.lightsOnWhileAway(count: 3))))
    }

    // MARK: Doorbell

    @Test func theDoorbellPeeksOncePerRingOnlyWhenEnabled() {
        let (store, service, settings) = makeStore()
        let bell = Self.id("event.bell")
        service.add(HomeEntity(id: bell, name: "Front door", kind: .event, deviceClass: "doorbell",
                               state: HomeEntityState(raw: "unknown")))
        settings.homeDoorbellTrigger = bell.rawValue
        var posted: [NotchAlert] = []
        let source = HomeAlertSource(store: store) { posted.append($0) }
        let at = Date.now
        source.handle(.triggered(bell, at: at))
        #expect(posted.isEmpty, "disabled: no peek")
        source.update(enabled: true)
        source.handle(.triggered(bell, at: at))
        source.handle(.triggered(bell, at: at))
        source.handle(.triggered(Self.id("event.other"), at: at.addingTimeInterval(1)))
        #expect(posted.count == 1)
        #expect(posted.first?.source == .home)
        #expect(posted.first?.module == .home)
        #expect(posted.first?.symbol == "bell.fill")
        #expect(posted.first?.detail == "Front door")
        source.update(enabled: false)
    }

    @Test func aRingIsRememberedForTheCameraCard() {
        let (store, _, settings) = makeStore()
        let bell = Self.id("event.bell")
        settings.homeDoorbellTrigger = bell.rawValue
        let at = Date.now
        store.handle(.triggered(bell, at: at))
        #expect(store.ring?.at == at)
        #expect(store.isRingFresh(at: at.addingTimeInterval(60)))
        #expect(!store.isRingFresh(at: at.addingTimeInterval(HomeStore.ringFreshness + 1)))
        store.handle(.triggered(Self.id("event.other"), at: at.addingTimeInterval(5)))
        #expect(store.ring?.at == at, "only the chosen doorbell counts")
    }

    @Test func forgettingClearsTheServerAndItsChoices() {
        let (store, service, settings) = makeStore()
        settings.homeFavourites = [Self.id("light.a").rawValue]
        settings.homeDoorbellTrigger = Self.id("event.bell").rawValue
        store.forget()
        #expect(service.disconnects == [true])
        #expect(settings.homeServer == nil)
        #expect(settings.homeFavourites.isEmpty)
        #expect(settings.homeLayout == HomeLayout(pages: settings.homeLayout.pages))
        #expect(settings.homeLayout.pages.count == 1)
        #expect(!settings.homeDidAutoSuggest, "the next server gets its own suggestions")
        #expect(settings.homeDoorbellTrigger == nil)
    }

    @Test func theDemoHomeLightsUp() async throws {
        let demo = HomeDemoService()
        let lamp = HomeDemoService.id("light.living_room_lamp")
        #expect(demo.entities[lamp]?.state.color != nil)
        try await demo.perform(.turnOff(lamp))
        #expect(demo.entities[lamp]?.state.isOn == false)
        #expect(demo.entities[lamp]?.state.color == nil)
        try await demo.perform(.turnOn(lamp))
        #expect(demo.entities[lamp]?.state.color != nil)
        let picture = try await demo.snapshot(camera: HomeDemoService.doorbellCamera)
        #expect(NSImage(data: picture) != nil)
    }

    // MARK: Review fixes

    @Test func anUntrustedServerIsNeverSavedUntilTrustWorks() async {
        let (store, service, settings) = makeStore()
        settings.homeServer = nil
        service.connectFailure = (.needsTrust(fingerprintSHA256: "ab"), HomeServiceError("Check the certificate."))
        store.normalize = { URL(string: "https://\($0)")! }
        store.setModuleEnabled(true)
        await store.connect(address: "ha.local:8123", token: "token")
        #expect(settings.homeServer == nil, "a relaunch must not resume an unpinned server")
        #expect(store.untrustedServer != nil)
        #expect(store.connectError == "Check the certificate.")

        service.trustFailure = HomeServiceError("The certificate changed.")
        await store.trustCertificate("ab")
        #expect(settings.homeServer == nil)
        #expect(store.connectError == "The certificate changed.")
        #expect(!store.isConnecting)

        service.trustFailure = nil
        await store.trustCertificate("ab")
        #expect(settings.homeServer?.pinnedCertificateSHA256 == "ab")
        #expect(store.untrustedServer == nil)
        #expect(store.connectError == nil)
    }

    @Test func trustingDoesNothingWithTheSectionOff() async {
        let (store, service, _) = makeStore()
        await store.trustCertificate("ab")
        #expect(service.trusted.isEmpty)
    }

    @Test func aCommandWithoutAPushStopsBeingPendingAfterTheFallback() async {
        let (store, service, _) = makeStore()
        store.pendingFallback = .milliseconds(40)
        let light = Self.light("light.a")
        service.add(light)
        store.activate(light)
        await settle { !service.performed.isEmpty }
        #expect(store.isPending(light.id))
        await settle { !store.isPending(light.id) }
        #expect(!store.isPending(light.id))
    }

    @Test func aFinishedDragWaitsForAPushWithItsLastValue() async {
        let (store, service, _) = makeStore()
        store.throttle = .seconds(60)
        store.pendingFallback = .seconds(60)
        let light = Self.light("light.a", on: true)
        service.add(light)
        store.drag(light, to: 0.3, final: false)
        store.drag(light, to: 0.7, final: true)
        await settle { service.performed.count >= 2 }
        // The push for the throttled 30 % arrives late: the tile keeps showing 70 %.
        var stale = light
        stale.state.brightness = 0.3
        service.entities[light.id] = stale
        store.handle(.statesChanged([light.id]))
        #expect(store.state(of: stale).brightness == 0.7)
        var settled = light
        settled.state.brightness = 0.7
        service.entities[light.id] = settled
        store.handle(.statesChanged([light.id]))
        #expect(!store.isPending(light.id))
    }

    @Test func theEarTimerOnlyRunsWhenConnectedAndAnEarCanShowIt() {
        let (store, service, settings) = makeStore()
        let door = Self.sensor("binary_sensor.front", deviceClass: "door", open: true, since: .now)
        service.add(door)
        settings.homeFavourites = [door.id.rawValue]
        settings.leftEar = .none
        settings.rightEar = .shelf
        store.setModuleEnabled(true)
        #expect(!store.hasScheduledEar, "no ear says what matters now")
        settings.leftEar = .automatic
        store.scheduleEar()
        #expect(store.hasScheduledEar)
        service.connection = .unreachable(reason: "Away.")
        store.handle(.connectionChanged)
        #expect(!store.hasScheduledEar, "disconnected: nothing to time")
    }
}
