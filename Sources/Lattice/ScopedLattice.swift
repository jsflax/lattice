import Foundation
#if canImport(Combine)
import Combine
#endif

// MARK: - Scope SQL Helpers

internal enum _ScopeSQL {
    /// Escapes single quotes for safe SQL string literal interpolation.
    @inline(__always)
    static func escapedLiteral(_ scopeKey: String) -> String {
        "'" + scopeKey.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// Literal scope equality predicate (`"scopeKey" = '<escaped>'` or `<table>."scopeKey" = '<escaped>'`).
    @inline(__always)
    static func literalPredicate(scopeKey: String, qualifiedTable: String? = nil) -> String {
        let lhs = qualifiedTable.map { "\($0).\"scopeKey\"" } ?? "\"scopeKey\""
        return "\(lhs) = \(escapedLiteral(scopeKey))"
    }

    /// Combine a literal scope predicate with an optional SQL WHERE fragment.
    static func conjoinLiteral(scopeKey: String?, qualifiedTable: String? = nil, where whereSQL: String?) -> String? {
        guard let scopeKey else { return whereSQL }
        let scopePred = literalPredicate(scopeKey: scopeKey, qualifiedTable: qualifiedTable)
        if let whereSQL, !whereSQL.isEmpty {
            return "(\(scopePred)) AND (\(whereSQL))"
        }
        return scopePred
    }

    /// Combine a parameterized `"scopeKey" = ?` predicate with an optional parameterized WHERE fragment.
    static func conjoinParameterized(
        scopeKey: String?,
        where whereSQL: String?,
        params: [QueryParameter]
    ) -> (sql: String?, params: [QueryParameter]) {
        guard let scopeKey else { return (whereSQL, params) }
        if let whereSQL, !whereSQL.isEmpty {
            return ("(\"scopeKey\" = ?) AND (\(whereSQL))", [.text(scopeKey)] + params)
        }
        return ("\"scopeKey\" = ?", [.text(scopeKey)])
    }

    /// Convenience overload for `Query._parameterizedPredicate()` return tuples.
    static func conjoinParameterized(
        scopeKey: String?,
        rendered: (sql: String, params: [QueryParameter])?
    ) -> (sql: String, params: [QueryParameter])? {
        let combined = conjoinParameterized(scopeKey: scopeKey, where: rendered?.sql, params: rendered?.params ?? [])
        guard let sql = combined.sql else { return nil }
        return (sql, combined.params)
    }
}

// MARK: - ScopedLattice

/// Lightweight scope-isolated view over a shared ``Lattice`` database handle.
///
/// `ScopedLattice` does NOT open an additional SQLite connection or file descriptor.
/// It wraps the parent ``Lattice`` handle and automatically injects `scopeKey` across:
/// - Writes (`add`, `add(_:preservingGlobalId:)`, `add(contentsOf:)`) — propagating
///   `scopeKey` to unmanaged linked children, link lists, unions, and geo lists via
///   `LatticeCore 4.0` (`add_in_scope`).
/// - Reads (`object`, `objects`, `count`, `TableResults`, `VirtualResults`, `DynamicResults`,
///   `fts5`, `vec0`, `rtree` / `withinBounds`, and `DynamicQuery`).
/// - Deletes (`delete(_:)`, `delete(_:where:)`) — strictly isolated to `scopeKey`.
/// - Table observers (`observe(_:where:block:)`) — backed by `scoped_lattice_view::add_table_observer`
///   so writes in unrelated scopes never wake observers in this scope.
/// - Sync v2 operations (`subscribe`, `unsubscribe`, `evict`, `sendEphemeral`, `observeEphemeral`).
public struct ScopedLattice: LatticeStoreProtocol {
    /// The underlying shared root ``Lattice`` store.
    public let rootLattice: Lattice

    /// The non-empty scope key this view is bound to (e.g., `"room:inc-42"`, `"catalog"`).
    public let scope: String

    /// ``LatticeStoreProtocol`` conformance returning `scope`.
    public var scopeKey: String? { scope }

    internal init(root: Lattice, scopeKey: String) {
        precondition(!scopeKey.isEmpty, "ScopedLattice requires a non-empty scopeKey")
        self.rootLattice = root
        self.scope = scopeKey
    }

    private func _requireScopedBackend() throws -> any ScopedStorageBackend {
        guard let scoped = rootLattice.backend as? any ScopedStorageBackend else {
            throw Lattice.Error.databaseError("Scoped storage is unsupported by this backend")
        }
        return scoped
    }

    // MARK: - Writes

    /// Inserts an unmanaged object stamped with this view's ``scope``.
    public func add<T: Model>(_ object: borrowing T) throws {
        guard !object.isManaged else {
            throw LatticeError.alreadyManaged
        }
        try _requireScopedBackend().addInScope(object._dynamicObject._ref, scopeKey: scope)
        rootLattice._noteWrite(tables: [T.entityName])
        object._registerIfNeeded()
    }

    /// Inserts an unmanaged object preserving `globalId`, stamped with this view's ``scope``.
    public func add<T: Model>(_ object: borrowing T, preservingGlobalId globalId: UUID) throws {
        guard !object.isManaged else {
            throw LatticeError.alreadyManaged
        }
        try _requireScopedBackend().addPreservingGlobalIdInScope(
            object._dynamicObject._ref,
            globalId: globalId,
            scopeKey: scope
        )
        rootLattice._noteWrite(tables: [T.entityName])
        object._registerIfNeeded()
    }

    /// Bulk-inserts unmanaged objects stamped with this view's ``scope``.
    public func add<S: Sequence>(contentsOf newElements: S) throws where S.Element: Model {
        let refs = try newElements.map { element -> any ObjectBackend in
            guard !element.isManaged else {
                throw LatticeError.alreadyManaged
            }
            return element._dynamicObject._ref
        }
        try _requireScopedBackend().addBulkInScope(refs, scopeKey: scope)
        rootLattice._noteWrite(tables: [S.Element.entityName])
    }

    /// Inserts an unmanaged virtual-model object stamped with this view's ``scope``.
    public func add(_ object: any VirtualModel) throws {
        guard let model = object as? any Model else {
            fatalError("VirtualModel type must also conform to Model")
        }
        guard !model.isManaged else { throw LatticeError.alreadyManaged }
        try _requireScopedBackend().addInScope(model._dynamicObject._ref, scopeKey: scope)
        rootLattice._noteWrite(tables: [type(of: model).entityName])
        model._registerIfNeeded()
    }

    // MARK: - Deletes (Scope-Isolated)

    /// Deletes a managed object only if it belongs to this view's ``scope``.
    @discardableResult
    public func delete<T: Model>(_ object: consuming T) -> Bool {
        guard let pk = object.primaryKey else { return false }
        guard self.object(T.self, primaryKey: pk) != nil else { return false }
        let removed = rootLattice.backend.remove(object._dynamicObject._ref)
        if removed { rootLattice._noteWrite(tables: [T.entityName]) }
        return removed
    }

    /// Deletes a managed virtual-model object only if it belongs to this view's ``scope``.
    @discardableResult
    public func delete(_ object: any VirtualModel) -> Bool {
        guard let model = object as? any Model else {
            fatalError("VirtualModel type must also conform to Model")
        }
        guard let pk = model.primaryKey else { return false }
        let table = type(of: model).entityName
        let existsInScope: Bool
        if Lattice._threadHoldsExplicitTransaction(identityHash: rootLattice.backend.identityHash) {
            let whereSQL = _ScopeSQL.conjoinLiteral(scopeKey: scope, where: "id = \(pk)")
            existsInScope = !rootLattice._writerTransactionRows(
                table: table,
                where: whereSQL,
                orderBy: nil,
                limit: 1,
                offset: nil,
                groupBy: nil,
                distinctBy: nil
            ).isEmpty
        } else {
            existsInScope = rootLattice.backend.count(
                table: table,
                where: "(\"scopeKey\" = ?) AND (id = ?)",
                groupBy: nil,
                distinctBy: nil,
                params: [.text(scope), .integer(pk)]
            ) > 0
        }
        guard existsInScope else { return false }
        let removed = rootLattice.backend.remove(model._dynamicObject._ref)
        if removed { rootLattice._noteWrite(tables: [table]) }
        return removed
    }

    /// Deletes matching rows strictly within this view's ``scope``.
    @discardableResult
    public func delete<T: Model>(_ modelType: T.Type = T.self,
                                 where predicate: ((Query<T>) -> Query<Bool>)? = nil) -> Bool {
        let rendered = predicate.map { $0(Query<T>())._parameterizedPredicate() }
        let scoped = _ScopeSQL.conjoinParameterized(
            scopeKey: scope,
            where: rendered?.sql,
            params: rendered?.params ?? []
        )
        let deleted = rootLattice.backend.deleteWhere(
            table: T.entityName,
            where: scoped.sql,
            params: scoped.params
        )
        if deleted { rootLattice._noteWrite(tables: [T.entityName]) }
        return deleted
    }

    // MARK: - Reads & Queries

    /// Fetches a single object by primary key, returning `nil` if absent or in a different scope.
    public func object<T: Model>(isolation: isolated (any Actor)? = #isolation,
                                 _ type: T.Type = T.self,
                                 primaryKey: Int64) -> T? {
        if Lattice._threadHoldsExplicitTransaction(identityHash: rootLattice.backend.identityHash) {
            let whereSQL = _ScopeSQL.conjoinLiteral(scopeKey: scope, where: "id = \(primaryKey)")
            return rootLattice._writerTransactionRows(
                table: type.entityName,
                where: whereSQL,
                orderBy: nil,
                limit: 1,
                offset: nil,
                groupBy: nil,
                distinctBy: nil
            ).first.map { T(dynamicObject: $0) }
        }
        return rootLattice.backend.objects(
            table: type.entityName,
            where: "(\"scopeKey\" = ?) AND (id = ?)",
            orderBy: nil,
            limit: 1,
            offset: nil,
            groupBy: nil,
            distinctBy: nil,
            params: [.text(scope), .integer(primaryKey)]
        ).first.map { T(dynamicObject: $0) }
    }

    /// Fetches a single object by `globalId`, returning `nil` if absent or in a different scope.
    public func object<T: Model>(_ type: T.Type = T.self, globalId: UUID) -> T? {
        let gid = globalId.uuidString.lowercased()
        if Lattice._threadHoldsExplicitTransaction(identityHash: rootLattice.backend.identityHash) {
            let whereSQL = _ScopeSQL.conjoinLiteral(scopeKey: scope, where: "globalId = '\(gid)'")
            return rootLattice._writerTransactionRows(
                table: type.entityName,
                where: whereSQL,
                orderBy: nil,
                limit: 1,
                offset: nil,
                groupBy: nil,
                distinctBy: nil
            ).first.map { T(dynamicObject: $0) }
        }
        return rootLattice.backend.objects(
            table: type.entityName,
            where: "(\"scopeKey\" = ?) AND (globalId = ?)",
            orderBy: nil,
            limit: 1,
            offset: nil,
            groupBy: nil,
            distinctBy: nil,
            params: [.text(scope), .text(gid)]
        ).first.map { T(dynamicObject: $0) }
    }

    /// Returns a live ``TableResults`` query automatically scoped to ``scope``.
    /// All chained `.where`, `.sortedBy`, `.withinBounds`, `.nearest`, `.matching`,
    /// `.groupedCounts`, and `.observe` calls remain pinned to ``scope``.
    public func objects<T: Model>(_ type: T.Type = T.self) -> TableResults<T> {
        TableResults(rootLattice, scopeKey: scope)
    }

    /// Returns polymorphic ``VirtualResults`` automatically scoped to ``scope``.
    public func objects<V>(_ virtualModel: V.Type) -> any VirtualResults<V> {
        rootLattice.schema!._generateVirtualResults(virtualModel, on: rootLattice, scopeKey: scope)
    }

    /// Counts rows of `type` within ``scope`` (optionally filtered by `predicate`).
    public func count<T: Model>(_ type: T.Type = T.self,
                                where predicate: ((Query<T>) -> Query<Bool>)? = nil) -> Int {
        if let predicate {
            return objects(type).where(predicate).count
        }
        return objects(type).count
    }

    // MARK: - Dynamic Queries & Search

    /// Returns a dynamic ``DynamicResults`` view automatically scoped to ``scope``.
    public func dynamicObjects(_ tableName: String) -> DynamicResults {
        DynamicResults(backend: rootLattice.backend, tableName: tableName, scopeKey: scope)
    }

    /// Executes a dynamic proximity / FTS / spatial search automatically scoped to ``scope``.
    public func dynamicNearest(
        table: String,
        bounds: [BoundsConstraintParam] = [],
        vectors: [VectorConstraintParam] = [],
        geos: [GeoConstraintParam] = [],
        texts: [TextConstraintParam] = [],
        where whereClause: String? = nil,
        sort: SortDescriptorParam,
        limit: Int
    ) -> [(object: DynamicObject, distances: [DistanceEntry])] {
        rootLattice.dynamicNearest(
            table: table,
            bounds: bounds,
            vectors: vectors,
            geos: geos,
            texts: texts,
            where: whereClause,
            sort: sort,
            limit: limit,
            scopeKey: scope
        )
    }

    // MARK: - Scoped Observation

    /// Observes mutations strictly within this view's ``scope``.
    /// Mutations in other scopes never invoke `block`.
    public func observe<T: Model>(_ modelType: T.Type,
                                  where predicate: LatticePredicate<T>? = nil,
                                  block: @escaping (CollectionChange) -> ()) -> AnyCancellable {
        rootLattice._observeScoped(modelType, scopeKey: scope, where: predicate?(Query()), block: block)
    }

    // MARK: - Transactions

    public func transaction<T>(isolation: isolated (any Actor)? = #isolation,
                               _ block: () throws -> T) rethrows -> T {
        try rootLattice.transaction(isolation: isolation, block)
    }

    public func withTransaction<T>(isolation: isolated (any Actor)? = #isolation,
                                   _ block: () throws -> T) throws -> T {
        try rootLattice.withTransaction(isolation: isolation, block)
    }

    // MARK: - Scope Lifecycle & Sync v2 Conveniences

    /// Records a scope access timestamp in `_lattice_scopes` for LRU management.
    public func touch() {
        rootLattice.touchScope(scope)
    }

    /// Subscribes this scope on the root store's Sync v2 session.
    public func subscribe() throws {
        try rootLattice.subscribe(scopes: [scope])
    }

    /// Unsubscribes this scope from the root store's Sync v2 session.
    public func unsubscribe() throws {
        try rootLattice.unsubscribe(scopes: [scope])
    }

    /// Outbox-suppressed local eviction of all local rows belonging to this scope.
    @discardableResult
    public func evict() throws -> EvictScopeResult {
        try rootLattice.evict(scopeKey: scope)
    }

    /// Returns this scope's persisted Sync v2 status from `_lattice_scopes`.
    public func status() throws -> ScopeStatus? {
        try rootLattice.scopeStatus(for: scope)
    }

    /// Marks this scope as pinned or unpinned for LRU eviction.
    public func setPinned(_ pinned: Bool) throws {
        try rootLattice.setScopePinned(scope, pinned: pinned)
    }

    /// Sends an unlogged `EPHEMERAL_DELTA` frame in this scope.
    public func sendEphemeral(streamId: UUID, seq: UInt64, payload: Data) throws {
        try rootLattice.sendEphemeral(scopeKey: scope, streamId: streamId, seq: seq, payload: payload)
    }

    /// Sends an unlogged `EPHEMERAL_DELTA` frame in this scope with auto-incremented `seq`.
    public func sendEphemeral(streamId: UUID, payload: Data) throws {
        try rootLattice.sendEphemeral(scopeKey: scope, streamId: streamId, payload: payload)
    }

    /// Observes inbound `EPHEMERAL_DELTA` frames belonging to this scope.
    public func observeEphemeral(_ handler: @escaping @Sendable (EphemeralDelta) -> Void) -> AnyCancellable {
        rootLattice.observeEphemeral(scopeKey: scope, handler)
    }

    /// AsyncStream of inbound `EPHEMERAL_DELTA` frames belonging to this scope.
    public var ephemeralStream: AsyncStream<EphemeralDelta> {
        rootLattice.ephemeralStream(scopeKey: scope)
    }
}

// MARK: - Lattice + LatticeStoreProtocol & scoped(_:)

extension Lattice: LatticeStoreProtocol {
    public var scopeKey: String? { nil }
    public var rootLattice: Lattice { self }

    /// Returns a lightweight ``ScopedLattice`` view bound to `scopeKey` over
    /// this shared database handle (zero extra SQLite connections or FDs).
    public func scoped(_ scopeKey: String) -> ScopedLattice {
        ScopedLattice(root: self, scopeKey: scopeKey)
    }
}
