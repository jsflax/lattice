import Foundation
import Testing
#if canImport(Combine)
import Combine
#endif
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(MapKit)
import MapKit
#endif
@testable import Lattice
import CLatticeTestSQLite

// MARK: - Test Models (ScopedLatticeTests)

@Model final class V2ScopedChild {
    var label: String = ""

    init(label: String = "") {
        self.label = label
    }
}

@Model final class V2ScopedItem {
    @Unique var code: String = ""
    @Unique(allowsUpsert: true) var upsertKey: String = ""
    var title: String = ""
    var priority: Int = 0
    var owner: V2ScopedChild?
    var tags: Lattice.List<V2ScopedChild> = Lattice.List()

    init(code: String = "", upsertKey: String = "", title: String = "", priority: Int = 0) {
        self.code = code
        self.upsertKey = upsertKey
        self.title = title
        self.priority = priority
    }
}

@Model final class V2ScopedDoc {
    var category: String = ""
    @FullText var body: String = ""
    var embedding: FloatVector = FloatVector([])

    init(category: String = "", body: String = "", embedding: [Float] = []) {
        self.category = category
        self.body = body
        self.embedding = FloatVector(embedding)
    }
}

@Model final class V2ScopedPlace {
    var name: String = ""
    var location: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 0, longitude: 0)

    init(name: String = "", lat: Double = 0, lon: Double = 0) {
        self.name = name
        self.location = CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}

@Model final class V2ScopedGeoListPlace {
    var name: String = ""
    var areas: Lattice.List<CLLocationCoordinate2D>

    init(name: String = "", coords: [(Double, Double)] = []) {
        self.name = name
        for (lat, lon) in coords {
            self.areas.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
        }
    }
}

@VirtualModel protocol V2ScopedFeedEntry {
    var title: String { get set }
    var rank: Int { get set }
    var content: String { get set }
    var embedding: FloatVector { get set }
}

@Model final class V2ScopedNote: V2ScopedFeedEntry {
    var title: String = ""
    var rank: Int = 0
    @FullText var content: String = ""
    var embedding: FloatVector = FloatVector([])

    init(title: String = "", rank: Int = 0, content: String = "", embedding: [Float] = []) {
        self.title = title
        self.rank = rank
        self.content = content
        self.embedding = FloatVector(embedding)
    }
}

@Model final class V2ScopedTask: V2ScopedFeedEntry {
    var title: String = ""
    var rank: Int = 0
    @FullText var content: String = ""
    var embedding: FloatVector = FloatVector([])

    init(title: String = "", rank: Int = 0, content: String = "", embedding: [Float] = []) {
        self.title = title
        self.rank = rank
        self.content = content
        self.embedding = FloatVector(embedding)
    }
}

// MARK: - ScopedLatticeTests

@Suite("ScopedLattice & Epoch 10 Storage Isolation")
final class ScopedLatticeTests: BaseTest {

    private func sqliteInt64(_ url: URL, sql: String) throws -> Int64 {
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
        defer { if let stmt { sqlite3_finalize(stmt) } }
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        return sqlite3_column_int64(stmt, 0)
    }

    @Test func crudReadsDeletesAndSpecialScopeKeyIsolation() throws {
        let lattice = try testLattice(V2ScopedItem.self, V2ScopedChild.self)
        let scopeA = "room:alpha"
        // Exercise SQL single-quote & double-quote escaping in scope keys.
        let scopeB = "tenant's:\"beta\" room"

        let a = lattice.scoped(scopeA)
        let b = lattice.scoped(scopeB)

        let itemA1 = V2ScopedItem(code: "c1", upsertKey: "u1", title: "Alpha One", priority: 10)
        let itemA2 = V2ScopedItem(code: "c2", upsertKey: "u2", title: "Alpha Two", priority: 2)
        let preservedID = UUID()
        let itemB1 = V2ScopedItem(code: "c1", upsertKey: "u1", title: "Beta One", priority: 9)

        try a.add(itemA1)
        try a.add(itemA2)
        try b.add(itemB1, preservingGlobalId: preservedID)

        // Bulk add in scope B
        let bulkB = [
            V2ScopedItem(code: "c3", upsertKey: "u3", title: "Beta Two", priority: 5),
            V2ScopedItem(code: "c4", upsertKey: "u4", title: "Beta Three", priority: 1)
        ]
        try b.add(contentsOf: bulkB)

        // Counts & objects isolation
        #expect(a.count(V2ScopedItem.self) == 2)
        #expect(b.count(V2ScopedItem.self) == 3)
        #expect(lattice.count(V2ScopedItem.self) == 5)
        #expect(a.count(V2ScopedItem.self, where: { $0.priority >= 5 }) == 1)
        #expect(b.count(V2ScopedItem.self, where: { $0.priority >= 5 }) == 2)

        let aTitles = a.objects(V2ScopedItem.self).sortedBy(\.priority, order: .reverse).snapshot().map(\.title)
        #expect(aTitles == ["Alpha One", "Alpha Two"])
        let bTitles = b.objects(V2ScopedItem.self).sortedBy(\.priority, order: .reverse).snapshot().map(\.title)
        #expect(bTitles == ["Beta One", "Beta Two", "Beta Three"])

        // groupedCounts isolation
        let aGroups = try a.objects(V2ScopedItem.self).groupedCounts(by: \.title)
        #expect(Set(aGroups.map(\.key)) == Set(["Alpha One", "Alpha Two"]))

        // PK and globalId lookups enforce scope boundary
        let pkA1 = try #require(itemA1.primaryKey)
        let pkB1 = try #require(itemB1.primaryKey)
        #expect(a.object(V2ScopedItem.self, primaryKey: pkA1)?.title == "Alpha One")
        #expect(a.object(V2ScopedItem.self, primaryKey: pkB1) == nil)
        #expect(b.object(V2ScopedItem.self, globalId: preservedID)?.title == "Beta One")
        #expect(a.object(V2ScopedItem.self, globalId: preservedID) == nil)

        // In-transaction reads respect scope isolation
        try a.withTransaction {
            let inTxn = V2ScopedItem(code: "c9", upsertKey: "u9", title: "InTxn Alpha", priority: 99)
            try a.add(inTxn)
            let pk = try #require(inTxn.primaryKey)
            #expect(a.object(V2ScopedItem.self, primaryKey: pk)?.title == "InTxn Alpha")
            #expect(b.object(V2ScopedItem.self, primaryKey: pk) == nil)
            #expect(a.count(V2ScopedItem.self) == 3)
            #expect(b.count(V2ScopedItem.self) == 3)
        }

        // Cross-scope delete(_ object:) must refuse and leave the foreign row intact
        let fetchedB1 = try #require(b.object(V2ScopedItem.self, globalId: preservedID))
        #expect(a.delete(fetchedB1) == false)
        #expect(b.object(V2ScopedItem.self, globalId: preservedID) != nil)

        // Scoped delete(_:where:) affects only the target scope
        #expect(a.delete(V2ScopedItem.self, where: { $0.priority < 50 }) == true)
        #expect(a.count(V2ScopedItem.self) == 1)
        #expect(b.count(V2ScopedItem.self) == 3)
    }

    @Test func scopedUniqueConstraintsAllowCrossScopeDuplicatesAndEnforceIntraScope() throws {
        let lattice = try testLattice(V2ScopedItem.self, V2ScopedChild.self)
        let a = lattice.scoped("room:unique-a")
        let b = lattice.scoped("room:unique-b")

        try a.add(V2ScopedItem(code: "dup-code", upsertKey: "dup-upsert", title: "A1", priority: 1))
        // Identical unique + upsert keys in a different scope succeed independently
        try b.add(V2ScopedItem(code: "dup-code", upsertKey: "dup-upsert", title: "B1", priority: 2))
        #expect(a.count(V2ScopedItem.self) == 1)
        #expect(b.count(V2ScopedItem.self) == 1)

        // Same-scope duplicate non-upsert `@Unique` fails
        #expect(throws: LatticeError.self) {
            try a.add(V2ScopedItem(code: "dup-code", upsertKey: "distinct-upsert", title: "A-fail", priority: 3))
        }

        // Same-scope `@Unique(allowsUpsert: true)` updates in place without touching scope B
        try a.add(V2ScopedItem(code: "dup-code", upsertKey: "dup-upsert", title: "A1-updated", priority: 10))
        #expect(a.count(V2ScopedItem.self) == 1)
        #expect(a.objects(V2ScopedItem.self).first?.title == "A1-updated")
        #expect(b.objects(V2ScopedItem.self).first?.title == "B1")
    }

    @Test func linkedChildrenAndListsInheritParentScope() throws {
        let lattice = try testLattice(V2ScopedItem.self, V2ScopedChild.self)
        let a = lattice.scoped("room:links-a")
        let b = lattice.scoped("room:links-b")

        let parent = V2ScopedItem(code: "p1", upsertKey: "up1", title: "Parent A")
        parent.owner = V2ScopedChild(label: "Owner A")
        parent.tags.append(V2ScopedChild(label: "Tag A1"))
        parent.tags.append(V2ScopedChild(label: "Tag A2"))
        try a.add(parent)

        #expect(a.count(V2ScopedChild.self) == 3)
        #expect(b.count(V2ScopedChild.self) == 0)
        #expect(Set(a.objects(V2ScopedChild.self).snapshot().map(\.label)) == Set(["Owner A", "Tag A1", "Tag A2"]))
    }

    @Test func fts5AndVec0ScopedQueriesWithoutCrossScopeStarvation() throws {
        let lattice = try testLattice(V2ScopedDoc.self)
        let a = lattice.scoped("room:search-a")
        let b = lattice.scoped("room:search-b")

        // Insert 10 exact-match vectors in scope B (more than 2*k for k=2)
        // plus 2 farther vectors in scope A to prove filtered vec0 kNN is never starved.
        for i in 0..<10 {
            try b.add(V2ScopedDoc(
                category: "shared",
                body: "orbital sync engine delta \(i)",
                embedding: [1.0, 0.0, 0.0, 0.0]
            ))
        }
        try a.add(V2ScopedDoc(
            category: "shared",
            body: "orbital sync engine alpha first",
            embedding: [0.4, 0.6, 0.0, 0.0]
        ))
        try a.add(V2ScopedDoc(
            category: "shared",
            body: "orbital sync engine alpha second",
            embedding: [0.2, 0.8, 0.0, 0.0]
        ))
        try a.add(V2ScopedDoc(
            category: "other",
            body: "unrelated gardening notes",
            embedding: [0.0, 0.0, 0.0, 1.0]
        ))

        // FTS5 scoped matching (with limit: 2 vs 10 noise rows in scope B -> proves zero LIMIT starvation)
        let ftsA = a.objects(V2ScopedDoc.self).matching("orbital", on: \.body, limit: 2)
        #expect(ftsA.count == 2)
        let ftsBodies = Set(ftsA.snapshot().map(\.object.body))
        #expect(ftsBodies == Set(["orbital sync engine alpha first", "orbital sync engine alpha second"]))

        // vec0 L2 scoped nearest (must return both closer scope A vectors, never scope B!)
        let vecL2 = a.objects(V2ScopedDoc.self)
            .nearest(to: FloatVector([1.0, 0.0, 0.0, 0.0]), on: \.embedding, limit: 2, distance: .l2)
            .snapshot()
        #expect(vecL2.count == 2)
        #expect(vecL2[0].object.body == "orbital sync engine alpha first")
        #expect(vecL2[1].object.body == "orbital sync engine alpha second")

        // vec0 cosine scoped nearest
        let vecCos = a.objects(V2ScopedDoc.self)
            .nearest(to: FloatVector([1.0, 0.0, 0.0, 0.0]), on: \.embedding, limit: 2, distance: .cosine)
            .snapshot()
        #expect(vecCos.count == 2)
        #expect(vecCos[0].object.body == "orbital sync engine alpha first")
    }

    @Test func rtreeSingleAndGeoListWithinBoundsAndNearestIsolation() throws {
        let lattice = try testLattice(V2ScopedPlace.self, V2ScopedGeoListPlace.self)
        let a = lattice.scoped("room:geo-a")
        let b = lattice.scoped("room:geo-b")

        // Single GeoBounds
        try a.add(V2ScopedPlace(name: "SF Alpha", lat: 37.7749, lon: -122.4194))
        try b.add(V2ScopedPlace(name: "SF Beta", lat: 37.7750, lon: -122.4195))

        let bboxA = a.objects(V2ScopedPlace.self)
            .withinBounds(\.location, minLat: 37.7, maxLat: 37.8, minLon: -122.5, maxLon: -122.3)
        #expect(bboxA.count == 1)
        #expect(bboxA.snapshot().map(\.name) == ["SF Alpha"])

        let nearA = a.objects(V2ScopedPlace.self)
            .nearest(to: (latitude: 37.7749, longitude: -122.4194), on: \.location, maxDistance: 5, unit: .kilometers, limit: 5)
            .snapshot()
        #expect(nearA.map(\.object.name) == ["SF Alpha"])

        // List<GeoBounds> withinBounds (verifies table-qualified scopeKey avoids ambiguous column SQL error)
        let regionA = V2ScopedGeoListPlace(name: "Region Alpha")
        try a.add(regionA)
        regionA.areas.append(CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194))
        regionA.areas.append(CLLocationCoordinate2D(latitude: 37.7800, longitude: -122.4100))

        let regionB = V2ScopedGeoListPlace(name: "Region Beta")
        try b.add(regionB)
        regionB.areas.append(CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194))

        let listBBoxA = a.objects(V2ScopedGeoListPlace.self)
            .withinBounds(\.areas, minLat: 37.7, maxLat: 37.8, minLon: -122.5, maxLon: -122.3)
        #expect(listBBoxA.count == 1)
        #expect(listBBoxA.snapshot().map(\.name) == ["Region Alpha"])
    }

    @Test func virtualModelScopedQueriesBothPackAndCompatPaths() throws {
        let lattice = try testLattice(V2ScopedNote.self, V2ScopedTask.self)
        let a = lattice.scoped("room:virt-a")
        let b = lattice.scoped("room:virt-b")

        try a.add(V2ScopedNote(title: "Note A", rank: 1, content: "quantum search", embedding: [1, 0, 0, 0]))
        try a.add(V2ScopedTask(title: "Task A", rank: 2, content: "quantum build", embedding: [0.9, 0.1, 0, 0]))
        try b.add(V2ScopedNote(title: "Note B", rank: 1, content: "quantum secret", embedding: [1, 0, 0, 0]))
        try b.add(V2ScopedTask(title: "Task B", rank: 2, content: "quantum secret", embedding: [1, 0, 0, 0]))

        for forceCompat in [false, true] {
            Lattice.$_forceCompatPaths.withValue(forceCompat) {
                let virtA = a.objects(V2ScopedFeedEntry.self)
                #expect(virtA.count == 2)
                #expect(Set(virtA.snapshot().map(\.title)) == Set(["Note A", "Task A"]))

                let near = virtA.nearest(
                    to: FloatVector([1, 0, 0, 0]),
                    on: \.embedding,
                    limit: 5,
                    distance: .l2
                ).snapshot()
                #expect(Set(near.map(\.object.title)) == Set(["Note A", "Task A"]))
            }
        }
    }

    @Test func dynamicResultsDynamicQueryAndDynamicNearestScoping() throws {
        let url = testTemporaryDirectory.appending(path: "v2_dyn_scope_\(UUID().uuidString).sqlite")
        defer { try? Lattice.delete(for: .init(fileURL: url)) }

        let writer = try Lattice(V2ScopedDoc.self, configuration: .init(fileURL: url))
        defer { writer.close() }
        try writer.scoped("room:dyn-a").add(V2ScopedDoc(category: "ops", body: "incident triage alpha", embedding: [1, 0, 0, 0]))
        try writer.scoped("room:dyn-a").add(V2ScopedDoc(category: "eng", body: "incident review alpha", embedding: [0.8, 0.2, 0, 0]))
        try writer.scoped("room:dyn-b").add(V2ScopedDoc(category: "ops", body: "incident triage beta", embedding: [1, 0, 0, 0]))

        let scopedA = writer.scoped("room:dyn-a")
        #expect(scopedA.dynamicObjects("V2ScopedDoc").count == 2)
        let opsInA = scopedA.dynamicObjects("V2ScopedDoc").where("category = 'ops'").snapshot()
        #expect(opsInA.count == 1)
        #expect(opsInA.first?["body"] as? String == "incident triage alpha")

        // Parameterized groupedCounts keeps caller `?` bindings intact alongside appended scopeKey binding
        let grouped = try scopedA.dynamicObjects("V2ScopedDoc")
            .where("category = ?")
            .groupedCounts(by: "category", parameters: [.text("ops")])
        #expect(grouped == [GroupedCount(key: "ops", count: 1)])

        // DynamicQuery.scopedWhereSQL blocks user overrides of scopeKey
        let props = [PropertyInfo(name: "category", kind: .primitive, columnType: .text)]
        let sql = try DynamicQuery.scopedWhereSQL(["category": "ops"], scopeKey: "room:dyn-a", schema: props)
        #expect(sql.contains("scopeKey"))
        #expect(throws: DynamicQueryError.unknownProperty("scopeKey")) {
            _ = try DynamicQuery.scopedWhereSQL(["scopeKey": "room:dyn-b"], scopeKey: "room:dyn-a", schema: props)
        }

        // Dynamic nearest in scope A never returns scope B
        let hits = scopedA.dynamicNearest(
            table: "V2ScopedDoc",
            texts: [TextConstraintParam(column: "body", searchText: "incident", limit: 10)],
            sort: SortDescriptorParam(kind: .textRank, column: "body", ascending: true),
            limit: 10
        )
        #expect(hits.count == 2)
        #expect(hits.allSatisfy { (($0.object["body"] as? String) ?? "").contains("alpha") })
    }

    @Test func scopedObserversNeverFireForOtherScopes() async throws {
        let lattice = try testLattice(V2ScopedItem.self, V2ScopedChild.self)
        let a = lattice.scoped("room:obs-a")
        let b = lattice.scoped("room:obs-b")

        final class EventBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [CollectionChange] = []
            func append(_ c: CollectionChange) { lock.lock(); items.append(c); lock.unlock() }
            func snapshot() -> [CollectionChange] { lock.lock(); defer { lock.unlock() }; return items }
        }
        let eventsA = EventBox()
        let filteredEventsA = EventBox()

        let tokenA = a.observe(V2ScopedItem.self) { change in
            eventsA.append(change)
        }
        let filteredTokenA = a.observe(V2ScopedItem.self, where: { $0.priority >= 10 }) { change in
            filteredEventsA.append(change)
        }
        defer { tokenA.cancel(); filteredTokenA.cancel() }

        // Write into scope B — must NOT wake scope A observers
        try b.add(V2ScopedItem(code: "b1", upsertKey: "ub1", title: "B1", priority: 99))
        try await Task.sleep(for: .milliseconds(120))
        #expect(eventsA.snapshot().count == 0)
        #expect(filteredEventsA.snapshot().count == 0)

        // Write and update in scope A — wait for the filtered insert to fire BEFORE deleting,
        // because filtered observers check live row membership asynchronously on ObserverDeliveryWorker.
        let itemA = V2ScopedItem(code: "a1", upsertKey: "ua1", title: "A1", priority: 20)
        try a.add(itemA)
        itemA.title = "A1-edited"

        let insertDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < insertDeadline {
            if filteredEventsA.snapshot().contains(where: { if case .insert = $0 { return true }; return false }) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        // Now delete in scope A — must wake both unfiltered and filtered scope A observers
        #expect(a.delete(itemA) == true)

        let deleteDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deleteDeadline {
            let done = eventsA.snapshot().count >= 3 && filteredEventsA.snapshot().contains {
                if case .delete = $0 { return true }
                return false
            }
            if done { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let finalA = eventsA.snapshot()
        let finalFilteredA = filteredEventsA.snapshot()

        #expect(finalA.count >= 3)
        #expect(finalFilteredA.contains { if case .insert = $0 { return true }; return false })
        #expect(finalFilteredA.contains { if case .delete = $0 { return true }; return false })
    }

    @Test func evictScopeRemovesAllScopedDataWithoutAuditOrOutboxDeletes() throws {
        let url = testTemporaryDirectory.appending(path: "v2_evict_\(UUID().uuidString).sqlite")
        defer { try? Lattice.delete(for: .init(fileURL: url)) }

        let lattice = try Lattice(V2ScopedItem.self, V2ScopedChild.self, V2ScopedDoc.self,
                                  configuration: .init(fileURL: url))
        defer { lattice.close() }

        let a = lattice.scoped("room:evict-a")
        let b = lattice.scoped("room:evict-b")

        let parentA = V2ScopedItem(code: "ea1", upsertKey: "uea1", title: "Evict Me")
        parentA.owner = V2ScopedChild(label: "Child A")
        parentA.tags.append(V2ScopedChild(label: "Tag A"))
        try a.add(parentA)
        try a.add(V2ScopedDoc(category: "ops", body: "evictable vector doc", embedding: [1, 0, 0, 0]))

        let parentB = V2ScopedItem(code: "eb1", upsertKey: "ueb1", title: "Keep Me")
        parentB.owner = V2ScopedChild(label: "Child B")
        try b.add(parentB)
        try b.add(V2ScopedDoc(category: "ops", body: "surviving vector doc", embedding: [0, 1, 0, 0]))

        let auditDeletesBefore = try sqliteInt64(url, sql: "SELECT COUNT(*) FROM AuditLog WHERE operation = 'DELETE'")
        let outboxBefore = try sqliteInt64(url, sql: "SELECT COUNT(*) FROM _lattice_sync_outbox_v2")

        let result = try a.evict()
        #expect(result.modelRowsDeleted >= 4) // parentA + 2 children + docA
        #expect(a.count(V2ScopedItem.self) == 0)
        #expect(a.count(V2ScopedChild.self) == 0)
        #expect(a.count(V2ScopedDoc.self) == 0)

        // Scope B is 100% untouched
        #expect(b.count(V2ScopedItem.self) == 1)
        #expect(b.count(V2ScopedChild.self) == 1)
        #expect(b.count(V2ScopedDoc.self) == 1)

        // EVICT != DELETE: zero AuditLog DELETEs and zero outbox v2 rows created by eviction
        let auditDeletesAfter = try sqliteInt64(url, sql: "SELECT COUNT(*) FROM AuditLog WHERE operation = 'DELETE'")
        let outboxAfter = try sqliteInt64(url, sql: "SELECT COUNT(*) FROM _lattice_sync_outbox_v2")
        #expect(auditDeletesAfter == auditDeletesBefore)
        #expect(outboxAfter == outboxBefore)
    }

    @Test func latticeStoreProtocolPolymorphismAndSendableReferencePreserveScope() throws {
        func insertAndCount<S: LatticeStoreProtocol>(_ store: S, code: String) throws -> Int {
            try store.add(V2ScopedItem(code: code, upsertKey: "uk-\(code)", title: "ViaProtocol"))
            return store.count(V2ScopedItem.self)
        }

        let lattice = try testLattice(V2ScopedItem.self, V2ScopedChild.self)
        let scopedA = lattice.scoped("room:proto-a")
        let scopedB = lattice.scoped("room:proto-b")

        #expect(try insertAndCount(scopedA, code: "p1") == 1)
        #expect(try insertAndCount(scopedB, code: "p1") == 1)
        #expect(try insertAndCount(lattice, code: "p2") == 3)
        #expect(lattice.scopeKey == nil)
        #expect(scopedA.scopeKey == "room:proto-a")

        // SendableReference preserves scopeKey across resolution
        let ref = scopedA.objects(V2ScopedItem.self).sendableReference
        let resolved = try #require(ref.resolve(on: lattice))
        #expect(resolved.scopeKey == "room:proto-a")
        #expect(resolved.count == 1)
    }

    #if canImport(SwiftUI)
    @Test @MainActor func swiftUIScopeEnvironmentDefaultsAndSetters() throws {
        var env = EnvironmentValues()
        #expect(env.latticeScope == nil)
        env.latticeScope = "room:swiftui-1"
        #expect(env.latticeScope == "room:swiftui-1")
        env.latticeScope = nil
        #expect(env.latticeScope == nil)
    }
    #endif
}
