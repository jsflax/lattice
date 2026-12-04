import Foundation
#if canImport(Combine)
import Combine
#endif

/// Shared read, write, query, observation, and transaction interface implemented
/// by both ``Lattice`` (unscoped root store) and ``ScopedLattice`` (scope-isolated
/// view wrapping a shared store handle).
///
/// Services, repositories, and SwiftUI views can program against
/// `LatticeStoreProtocol` so the exact same code operates over a root store or
/// a flattened `store.scoped("room:\(code)")` view.
public protocol LatticeStoreProtocol {
    /// The scope key bound to this view (`nil` for an unscoped root ``Lattice``).
    var scopeKey: String? { get }

    /// The underlying root ``Lattice`` handle.
    var rootLattice: Lattice { get }

    // MARK: - Writes

    func add<T: Model>(_ object: borrowing T) throws
    func add<T: Model>(_ object: borrowing T, preservingGlobalId globalId: UUID) throws
    func add<S: Sequence>(contentsOf newElements: S) throws where S.Element: Model
    func add(_ object: any VirtualModel) throws

    @discardableResult func delete<T: Model>(_ object: consuming T) -> Bool
    @discardableResult func delete<T: Model>(_ modelType: T.Type, where: ((Query<T>) -> Query<Bool>)?) -> Bool
    @discardableResult func delete(_ object: any VirtualModel) -> Bool

    // MARK: - Reads & Queries

    func object<T: Model>(isolation: isolated (any Actor)?, _ type: T.Type, primaryKey: Int64) -> T?
    func object<T: Model>(_ type: T.Type, globalId: UUID) -> T?
    func objects<T: Model>(_ type: T.Type) -> TableResults<T>
    func objects<V>(_ virtualModel: V.Type) -> any VirtualResults<V>
    func count<T: Model>(_ type: T.Type, where: ((Query<T>) -> Query<Bool>)?) -> Int

    // MARK: - Dynamic Queries & Search

    func dynamicObjects(_ tableName: String) -> DynamicResults
    func dynamicNearest(
        table: String,
        bounds: [BoundsConstraintParam],
        vectors: [VectorConstraintParam],
        geos: [GeoConstraintParam],
        texts: [TextConstraintParam],
        where whereClause: String?,
        sort: SortDescriptorParam,
        limit: Int
    ) -> [(object: DynamicObject, distances: [DistanceEntry])]

    // MARK: - Observation

    func observe<T: Model>(_ modelType: T.Type, where: LatticePredicate<T>?, block: @escaping (CollectionChange) -> ()) -> AnyCancellable

    // MARK: - Transactions

    func transaction<T>(isolation: isolated (any Actor)?, _ block: () throws -> T) rethrows -> T
    func withTransaction<T>(isolation: isolated (any Actor)?, _ block: () throws -> T) throws -> T
}

public extension LatticeStoreProtocol {
    func object<T: Model>(isolation: isolated (any Actor)? = #isolation, _ type: T.Type = T.self, primaryKey: Int64) -> T? {
        object(isolation: isolation, type, primaryKey: primaryKey)
    }

    func object<T: Model>(_ type: T.Type = T.self, globalId: UUID) -> T? {
        object(type, globalId: globalId)
    }

    func objects<T: Model>(_ type: T.Type = T.self) -> TableResults<T> {
        objects(type)
    }

    func count<T: Model>(_ type: T.Type = T.self) -> Int {
        count(type, where: nil)
    }

    @discardableResult
    func delete<T: Model>(_ modelType: T.Type = T.self) -> Bool {
        delete(modelType, where: nil)
    }

    func observe<T: Model>(_ modelType: T.Type, block: @escaping (CollectionChange) -> ()) -> AnyCancellable {
        observe(modelType, where: nil, block: block)
    }

    func transaction<T>(isolation: isolated (any Actor)? = #isolation, _ block: () throws -> T) rethrows -> T {
        try transaction(isolation: isolation, block)
    }

    func withTransaction<T>(isolation: isolated (any Actor)? = #isolation, _ block: () throws -> T) throws -> T {
        try withTransaction(isolation: isolation, block)
    }

    func dynamicNearest(
        table: String,
        bounds: [BoundsConstraintParam] = [],
        vectors: [VectorConstraintParam] = [],
        geos: [GeoConstraintParam] = [],
        texts: [TextConstraintParam] = [],
        where whereClause: String? = nil,
        sort: SortDescriptorParam,
        limit: Int
    ) -> [(object: DynamicObject, distances: [DistanceEntry])] {
        dynamicNearest(
            table: table,
            bounds: bounds,
            vectors: vectors,
            geos: geos,
            texts: texts,
            where: whereClause,
            sort: sort,
            limit: limit
        )
    }
}
