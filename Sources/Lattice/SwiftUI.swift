import Foundation
#if canImport(SwiftUI)
import os
import SwiftUI
import Combine

private let latticeQueryLog = OSLog(subsystem: "io.engram.app", category: "FrameStall")

@MainActor
@propertyWrapper public struct LatticeQuery<T: Model>: @preconcurrency DynamicProperty {

    private class Wrapper: ObservableObject, @unchecked Sendable {
        @MainActor var wrappedValue: TableResults<T>
        let predicate: Predicate<T>
        var lastFetched = Date.now
        var lattice: Lattice?
        var scopeKey: String?

        @MainActor var fetchLimit: Int? {
            didSet {
                fetch()
            }
        }
        @MainActor var sortBy: KeyPathSort<T>? {
            didSet {
                fetch()
            }
        }
        private var tokens: [AnyCancellable] = []
        @MainActor private var debouncedFetchTask: Task<Void, Never>?
        deinit {
            tokens.forEach { $0.cancel() }
        }

        @MainActor init(predicate: @escaping Predicate<T>, fetchLimit: Int? = nil,
                        sortBy: KeyPathSort<T>?) {
            self.predicate = predicate
            self.fetchLimit = fetchLimit
            self.sortBy = sortBy
            self.wrappedValue = try! TableResults(LatticeEnvironmentKey.defaultValue)
        }

        @MainActor func fetch() {
            guard let lattice else {
                return
            }
            LatticePerf.bump(.fetches)
            LatticePerf.emitFetchEvent()
            let base: TableResults<T> = if let scopeKey {
                lattice.scoped(scopeKey).objects(T.self)
            } else {
                lattice.objects()
            }
            wrappedValue = base.where(predicate)
            if let sortBy {
                wrappedValue = wrappedValue._sorted(by: sortBy)
            }
            // Plan item A3: fetchLimit must be honored (it was a dead
            // parameter for the property wrapper's entire life).
            if let fetchLimit, var table = wrappedValue as? TableResults<T> {
                table._fetchLimit = fetchLimit
                wrappedValue = table
            }
            DispatchQueue.main.async {
                self.objectWillChange.send()
            }
        }

        /// Debounced fetch — coalesces rapid observer fires into a single fetch per frame.
        @MainActor func scheduleFetch() {
            guard debouncedFetchTask == nil else { return }
            debouncedFetchTask = Task { @MainActor in
                await Task.yield()  // yield to end of current run loop cycle
                self.debouncedFetchTask = nil
                self.fetch()
            }
        }

        private let historyDispatchQueue = DispatchQueue(label: "io.trader.wrapper.history")
        private var cancellable: AnyCancellable?

        @MainActor func updateWrappedValue(lattice: Lattice, scopeKey: String?) {
            // Rebind when the environment `\.lattice` changes identity (e.g. a hotel
            // switch, or a re-login after the previous handle was closed/deleted),
            // OR when the effective scope key changes.
            // Identity is the shared C++ ref pointer hash: a reopened DB for the same
            // path gets a fresh `impl_` because `close()` evicts the cache, so this
            // reliably detects the swap. (The previous bind-once guard kept observing
            // the stale — possibly closed — handle forever.)
            if let current = self.lattice,
               current.backend.identityHash == lattice.backend.identityHash,
               self.scopeKey == scopeKey {
                return  // same handle & scope — keep the existing observation
            }

            // Tear down the old observation before re-observing the new handle/scope,
            // otherwise the stale-handle token leaks and double-fires.
            tokens.forEach { $0.cancel() }
            tokens.removeAll()

            self.lattice = lattice
            self.scopeKey = scopeKey

            let base: TableResults<T> = if let scopeKey {
                lattice.scoped(scopeKey).objects(T.self)
            } else {
                lattice.objects()
            }
            base.where(predicate).observe { _ in
                Task { @MainActor in
                    self.scheduleFetch()
                }
            }.store(in: &tokens)
            fetch()
        }
    }
    
    @Environment(\.lattice)
    var lattice: Lattice
    @Environment(\.latticeScope)
    var environmentScope: String?
    @MainActor public var wrappedValue: TableResults<T> {
        wrapper.wrappedValue
    }
    
    @ObservedObject
    private var wrapper: Wrapper
    
    @MainActor public var projectedValue: LatticeQuery<T> {
        self
    }

    private let predicate: Predicate<T>
    private let explicitScope: String?
    @MainActor public var fetchLimit: Int? {
        get {
            wrapper.fetchLimit
        }
        nonmutating set {
            wrapper.fetchLimit = newValue
        }
    }
    public var sortBy: [SortDescriptor<T>] = []
    
    @MainActor public init<V>(predicate: @escaping Predicate<T> = { _ in true },
                              fetchLimit: Int? = nil,
                              sort: (any KeyPath<T, V> & Sendable)? = nil,
                              order: SortOrder? = nil,
                              scope: String? = nil) where V: Comparable {
        self.predicate = predicate
        self.explicitScope = scope
        self._wrapper = .init(wrappedValue: Wrapper(predicate: predicate, fetchLimit: fetchLimit, sortBy: sort.map { KeyPathSort<T>(column: _name(for: $0 as PartialKeyPath<T>), order: order ?? .forward) }))
    }
    
    @MainActor public init(fetchLimit: Int, scope: String? = nil) {
        self.predicate = { _ in true }
        self.explicitScope = scope
        self._wrapper = .init(wrappedValue: Wrapper(predicate: predicate, fetchLimit: fetchLimit, sortBy: nil))
    }

    /// Creates a scoped `@LatticeQuery` without requiring a sort key path.
    @MainActor public init(scope: String?,
                           predicate: @escaping Predicate<T> = { _ in true },
                           fetchLimit: Int? = nil) {
        self.predicate = predicate
        self.explicitScope = scope
        self._wrapper = .init(wrappedValue: Wrapper(predicate: predicate, fetchLimit: fetchLimit, sortBy: nil))
    }
    
    @MainActor public mutating func update() {
        wrapper.updateWrappedValue(lattice: lattice, scopeKey: explicitScope ?? environmentScope)
    }
}

public struct LatticeEnvironmentKey: EnvironmentKey {
    // try! is acceptable here per the 1.0 error policy: `.memory()` opens a
    // fresh private in-memory database with no schema — construction is
    // guaranteed-valid (no file IO, no schema to mismatch), so a failure
    // would be a programmer error inside Lattice itself, not a data/IO
    // condition.
    nonisolated(unsafe) public static var defaultValue: Lattice = try! Lattice(configuration: .init(storage: .memory()))
}
public struct LatticeSchemaEnvironmentKey: EnvironmentKey {
    nonisolated(unsafe) public static var defaultValue: [any Model.Type] = []
}
public struct LatticeScopeEnvironmentKey: EnvironmentKey {
    public static let defaultValue: String? = nil
}

extension EnvironmentValues {
    public var lattice: Lattice {
        get { self[LatticeEnvironmentKey.self] }
        set { self[LatticeEnvironmentKey.self] = newValue }
    }
    
    public var latticeSchema: [any Model.Type] {
        get { self[LatticeSchemaEnvironmentKey.self] }
        set { self[LatticeSchemaEnvironmentKey.self] = newValue }
    }

    public var latticeScope: String? {
        get { self[LatticeScopeEnvironmentKey.self] }
        set { self[LatticeScopeEnvironmentKey.self] = newValue }
    }
}

extension View {
    /// Sets the active Sync v2 scope key for descendant ``LatticeQuery`` properties.
    public func latticeScope(_ scopeKey: String?) -> some View {
        environment(\.latticeScope, scopeKey)
    }

    /// Injects both the root ``Lattice`` and the bound ``ScopedLattice/scope`` into
    /// the SwiftUI environment so descendant ``LatticeQuery`` properties automatically
    /// read from and observe that scope.
    public func lattice(_ scoped: ScopedLattice) -> some View {
        environment(\.lattice, scoped.rootLattice)
            .environment(\.latticeScope, scoped.scope)
    }
}

import SwiftUI

// Preview-only scaffolding — DEBUG-only so the shipping module carries neither
// the test model nor the view. @Bindable and the 2-parameter onChange(of:_:)
// are iOS 17+, so the view carries the full availability quadruple.
#if DEBUG

@Model
final class Person: @unchecked Sendable {
    var name: String
    var age: Int
}

@available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
struct TestView: View {
    @Bindable var person: Person

    var body: some View {
        VStack {
            Text("Age: \(person.age)")
        }.padding()
        Button("Increment Age") {
            person.age += 1
        }.onAppear {
            print(person.globalId)
        }.onChange(of: person) { oldValue, newValue in
            print("change")
        }
    }
}

#Preview {
    // appendingPathComponent / Task.sleep(nanoseconds:) instead of the iOS 16+
    // appending(path:) / Task.sleep(for:), so the preview body compiles at iOS 15.
    let lattice = try! Lattice(Person.self, configuration: .init(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("preview_lattice.sqlite")))
    let person = {
        var person = Person()
        // Preview-only scaffolding (DEBUG): a fresh unmanaged object into a
        // fresh temp-file lattice — try! keeps the preview body non-throwing.
        try! lattice.add(person)
        Task.detached { [ref = person.sendableReference] in
            let lattice = try! Lattice(Person.self, configuration: .init(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("preview_lattice.sqlite")))
            let person = ref.resolve(on: lattice)!
            print(person.globalId)
            while true {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                person.age += 1
            }
        }
        return person
    }()
    if #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) {
        TestView(person: lattice.object(primaryKey: person.primaryKey!)!)
    } else {
        Text("Preview requires iOS 17+")
    }
}
#endif  // DEBUG
#endif
