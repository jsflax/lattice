import Crypto
import Foundation

/// Safe SQL identifier validation and canonicalization shared across `SQLiteSyncV2Backend`
/// and `LatticePostgres`.
public enum PostgresIdentifier {
    /// Converts a logical model/property name into a safe lowercase snake-ish identifier fragment.
    /// E.g., `"ChatMessage"` -> `"chat_message"`, `"roomId"` -> `"room_id"`, `"Room"` -> `"room"`.
    public static func toSnakeCase(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count + 4)
        let chars = Array(raw)
        for (i, ch) in chars.enumerated() {
            if ch.isUppercase {
                if i > 0 {
                    let prev = chars[i - 1]
                    let nextIsLower = (i + 1 < chars.count) && chars[i + 1].isLowercase
                    if prev.isLowercase || prev.isNumber || (prev.isUppercase && nextIsLower) {
                        out.append("_")
                    }
                }
                out.append(ch.lowercased())
            } else if ch.isLowercase || ch.isNumber || ch == "_" {
                out.append(ch)
            } else {
                out.append("_")
            }
        }
        var collapsed = ""
        var prevUnderscore = false
        for ch in out {
            if ch == "_" {
                if !prevUnderscore && !collapsed.isEmpty {
                    collapsed.append("_")
                }
                prevUnderscore = true
            } else {
                collapsed.append(ch)
                prevUnderscore = false
            }
        }
        if collapsed.hasSuffix("_") {
            collapsed.removeLast()
        }
        return collapsed
    }

    public static func canonicalTableName(prefix: String, parts: [String]) -> String {
        let joined = parts.map(toSnakeCase).filter { !$0.isEmpty }.joined(separator: "_")
        return "\(prefix)\(joined)"
    }

    /// Validates that an identifier contains only `[a-zA-Z_][a-zA-Z0-9_]{0,62}` (PostgreSQL NAMEDATALEN = 63).
    public static func validate(_ identifier: String) throws {
        guard !identifier.isEmpty, identifier.utf8.count <= 63 else {
            throw SchemaManifestError.invalidIdentifier(identifier)
        }
        for (idx, scalar) in identifier.unicodeScalars.enumerated() {
            let isAlpha = (scalar >= "a" && scalar <= "z") || (scalar >= "A" && scalar <= "Z") || scalar == "_"
            let isDigit = scalar >= "0" && scalar <= "9"
            if idx == 0 {
                guard isAlpha else { throw SchemaManifestError.invalidIdentifier(identifier) }
            } else {
                guard isAlpha || isDigit else { throw SchemaManifestError.invalidIdentifier(identifier) }
            }
        }
    }

    /// Double-quotes a validated SQL identifier.
    public static func quoted(_ identifier: String) -> String {
        "\"\(identifier.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}

public typealias SyncV2Identifier = PostgresIdentifier

public enum SchemaManifestError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidIdentifier(String)
    case duplicateTableId(UInt32)
    case duplicateTableName(String)
    case reservedColumnIdZero(model: String, column: String)
    case duplicateColumnId(model: String, columnId: UInt16)
    case duplicateColumnName(model: String, column: String)
    case invalidVectorDimensions(model: String, column: String, dimensions: Int)
    case unknownUniqueColumn(model: String, column: String)
    case emptyUniqueConstraint(model: String)

    public var description: String {
        switch self {
        case .invalidIdentifier(let id):
            return "Invalid SQL identifier: '\(id)'"
        case .duplicateTableId(let id):
            return "Duplicate schema tableId: \(id)"
        case .duplicateTableName(let name):
            return "Duplicate schema table name: '\(name)'"
        case .reservedColumnIdZero(let model, let column):
            return "Model '\(model)' column '\(column)' cannot use reserved column id 0 (reserved for scope_key)"
        case .duplicateColumnId(let model, let columnId):
            return "Model '\(model)' has duplicate column id \(columnId)"
        case .duplicateColumnName(let model, let column):
            return "Model '\(model)' has duplicate column name '\(column)'"
        case .invalidVectorDimensions(let model, let column, let dim):
            return "Model '\(model)' vector column '\(column)' has invalid dimension \(dim)"
        case .unknownUniqueColumn(let model, let column):
            return "Model '\(model)' unique constraint references unknown column '\(column)'"
        case .emptyUniqueConstraint(let model):
            return "Model '\(model)' has an empty unique constraint"
        }
    }
}

public enum VectorDistanceMetric: String, Sendable, Hashable, Codable {
    case cosine
    case l2
    case innerProduct

    public var pgHNSWOperatorClass: String {
        switch self {
        case .cosine: return "vector_cosine_ops"
        case .l2: return "vector_l2_ops"
        case .innerProduct: return "vector_ip_ops"
        }
    }
}

public enum LatticeColumnType: Sendable, Hashable, Codable {
    case int64
    case double
    /// Unix epoch seconds stored as IEEE-754 `DOUBLE PRECISION` / SQLite `REAL`.
    case timestamp
    case bool
    case text
    case blob
    case uuid
    case jsonb
    case vector(dimensions: Int)
    /// Expands into `<col>_min_lat`, `<col>_max_lat`, `<col>_min_lon`, `<col>_max_lon`.
    case geoBounds

    public var canonicalTag: String {
        switch self {
        case .int64: return "int64"
        case .double: return "double"
        case .timestamp: return "timestamp"
        case .bool: return "bool"
        case .text: return "text"
        case .blob: return "blob"
        case .uuid: return "uuid"
        case .jsonb: return "jsonb"
        case .vector(let dim): return "vector(\(dim))"
        case .geoBounds: return "geoBounds"
        }
    }
}

public struct LatticeColumnDescriptor: Sendable, Hashable, Codable {
    /// 1-based column identifier used both for wire interning and `_col_hlcs` slot index.
    /// Slot 0 is always reserved for `scope_key`.
    public let id: UInt16
    /// Logical property / SQLite column name (e.g. `"title"`, `"createdAt"`).
    public let name: String
    /// Sanitized canonical SQL column name (e.g. `"title"`, `"created_at"`).
    public let pgColumnName: String
    public let type: LatticeColumnType
    public let nullable: Bool
    public let isIndexed: Bool
    public let isFullText: Bool
    public let vectorMetric: VectorDistanceMetric

    public init(
        id: UInt16,
        name: String,
        pgColumnName: String? = nil,
        type: LatticeColumnType,
        nullable: Bool = true,
        isIndexed: Bool = false,
        isFullText: Bool = false,
        vectorMetric: VectorDistanceMetric = .cosine
    ) {
        self.id = id
        self.name = name
        self.pgColumnName = pgColumnName ?? PostgresIdentifier.toSnakeCase(name)
        self.type = type
        self.nullable = nullable
        self.isIndexed = isIndexed
        self.isFullText = isFullText
        self.vectorMetric = vectorMetric
    }
}

public struct LatticeUniqueConstraint: Sendable, Hashable, Codable {
    public let name: String?
    /// Logical column names participating in the scoped `UNIQUE (tenant_id, scope_key, <cols>)` index.
    public let columns: [String]

    public init(name: String? = nil, columns: [String]) {
        self.name = name
        self.columns = columns
    }
}

public enum LatticeLinkKind: String, Sendable, Hashable, Codable {
    /// Single target object reference (`SetLink` LWW, `PRIMARY KEY (tenant_id, lhs)`).
    case toOne
    /// Ordered collection (`LinkListInsert`/`Move`/`Erase`, `PRIMARY KEY (tenant_id, global_id)` + `ord`).
    case toMany
}

public struct LatticeLinkDescriptor: Sendable, Hashable, Codable {
    public let tableId: UInt32
    public let ownerModel: String
    public let propertyName: String
    public let targetModel: String
    public let kind: LatticeLinkKind
    /// When `true`, includes `rhs_type TEXT` for polymorphic virtual links/lists.
    public let isVirtual: Bool
    /// Client SQLite link table name (e.g. `_Room_ChatMessage_messages`).
    public let sqliteTableName: String
    /// Canonical server table name (e.g. `lt_link_room_chat_message_messages`).
    public let pgTableName: String

    public init(
        tableId: UInt32,
        ownerModel: String,
        propertyName: String,
        targetModel: String,
        kind: LatticeLinkKind,
        isVirtual: Bool = false,
        sqliteTableName: String? = nil,
        pgTableName: String? = nil
    ) {
        self.tableId = tableId
        self.ownerModel = ownerModel
        self.propertyName = propertyName
        self.targetModel = targetModel
        self.kind = kind
        self.isVirtual = isVirtual
        self.sqliteTableName = sqliteTableName ?? "_\(ownerModel)_\(targetModel)_\(propertyName)"
        self.pgTableName = pgTableName ?? PostgresIdentifier.canonicalTableName(
            prefix: "lt_link_",
            parts: [ownerModel, targetModel, propertyName]
        )
    }
}

public struct LatticeUnionDescriptor: Sendable, Hashable, Codable {
    public let tableId: UInt32
    public let name: String
    public let sqliteTableName: String
    public let pgTableName: String
    public let payloadColumns: [LatticeColumnDescriptor]

    public init(
        tableId: UInt32,
        name: String,
        sqliteTableName: String? = nil,
        pgTableName: String? = nil,
        payloadColumns: [LatticeColumnDescriptor] = []
    ) {
        self.tableId = tableId
        self.name = name
        self.sqliteTableName = sqliteTableName ?? "_\(name)"
        self.pgTableName = pgTableName ?? PostgresIdentifier.canonicalTableName(
            prefix: "lt_union_",
            parts: [name]
        )
        self.payloadColumns = payloadColumns
    }
}

public struct LatticeGeoListDescriptor: Sendable, Hashable, Codable {
    public let tableId: UInt32
    public let ownerModel: String
    public let propertyName: String
    public let sqliteTableName: String
    public let pgTableName: String

    public init(
        tableId: UInt32,
        ownerModel: String,
        propertyName: String,
        sqliteTableName: String? = nil,
        pgTableName: String? = nil
    ) {
        self.tableId = tableId
        self.ownerModel = ownerModel
        self.propertyName = propertyName
        self.sqliteTableName = sqliteTableName ?? "_\(ownerModel)_\(propertyName)"
        self.pgTableName = pgTableName ?? PostgresIdentifier.canonicalTableName(
            prefix: "lt_geolist_",
            parts: [ownerModel, propertyName]
        )
    }
}

public struct LatticeModelDescriptor: Sendable, Hashable, Codable {
    public let tableId: UInt32
    /// Logical model name (e.g. `"Room"`, `"ChatMessage"`).
    public let name: String
    /// Client SQLite table name (defaults to `name`).
    public let sqliteTableName: String
    /// Canonical server table name (e.g. `"lt_room"`).
    public let pgTableName: String
    public let columns: [LatticeColumnDescriptor]
    public let uniqueConstraints: [LatticeUniqueConstraint]
    public let links: [LatticeLinkDescriptor]
    public let geoLists: [LatticeGeoListDescriptor]

    public init(
        tableId: UInt32,
        name: String,
        sqliteTableName: String? = nil,
        pgTableName: String? = nil,
        columns: [LatticeColumnDescriptor],
        uniqueConstraints: [LatticeUniqueConstraint] = [],
        links: [LatticeLinkDescriptor] = [],
        geoLists: [LatticeGeoListDescriptor] = []
    ) {
        self.tableId = tableId
        self.name = name
        self.sqliteTableName = sqliteTableName ?? name
        self.pgTableName = pgTableName ?? PostgresIdentifier.canonicalTableName(prefix: "lt_", parts: [name])
        self.columns = columns
        self.uniqueConstraints = uniqueConstraints
        self.links = links
        self.geoLists = geoLists
    }

    public func column(id: UInt16) -> LatticeColumnDescriptor? {
        columns.first { $0.id == id }
    }

    public func column(named name: String) -> LatticeColumnDescriptor? {
        columns.first { $0.name == name || $0.pgColumnName == name }
    }

    /// Total number of `_col_hlcs` slots required (slot 0 for `scope_key` + max column id).
    public var hlcSlotCount: Int {
        Int(columns.map(\.id).max() ?? 0) + 1
    }
}

/// Complete declarative schema manifest shared across `SQLiteSyncV2Backend`, `SyncV2Router`,
/// and `LatticePostgres`.
public struct LatticeSchemaManifest: Sendable, Hashable, Codable {
    public let schemaVersion: UInt32
    public let models: [LatticeModelDescriptor]
    public let unions: [LatticeUnionDescriptor]

    public init(
        schemaVersion: UInt32 = 1,
        models: [LatticeModelDescriptor],
        unions: [LatticeUnionDescriptor] = []
    ) {
        self.schemaVersion = schemaVersion
        self.models = models
        self.unions = unions
    }

    public var allLinks: [LatticeLinkDescriptor] {
        models.flatMap(\.links)
    }

    public var allGeoLists: [LatticeGeoListDescriptor] {
        models.flatMap(\.geoLists)
    }

    public func model(tableId: UInt32) -> LatticeModelDescriptor? {
        models.first { $0.tableId == tableId }
    }

    public func model(named name: String) -> LatticeModelDescriptor? {
        models.first { $0.name == name || $0.sqliteTableName == name || $0.pgTableName == name }
    }

    public func link(tableId: UInt32) -> LatticeLinkDescriptor? {
        allLinks.first { $0.tableId == tableId }
    }

    public func link(named name: String) -> LatticeLinkDescriptor? {
        allLinks.first { $0.sqliteTableName == name || $0.pgTableName == name || $0.propertyName == name }
    }

    public func union(tableId: UInt32) -> LatticeUnionDescriptor? {
        unions.first { $0.tableId == tableId }
    }

    public func union(named name: String) -> LatticeUnionDescriptor? {
        unions.first { $0.name == name || $0.sqliteTableName == name || $0.pgTableName == name }
    }

    public func geoList(tableId: UInt32) -> LatticeGeoListDescriptor? {
        allGeoLists.first { $0.tableId == tableId }
    }

    public func geoList(named name: String) -> LatticeGeoListDescriptor? {
        allGeoLists.first { $0.sqliteTableName == name || $0.pgTableName == name }
    }

    /// Resolves any tableId (model, link, union, or geo-list) to its canonical names & kind.
    public func tableInfo(tableId: UInt32) -> (logicalName: String, sqliteName: String, canonicalName: String, kind: WireV2TableKind)? {
        if let m = model(tableId: tableId) {
            return (m.name, m.sqliteTableName, m.pgTableName, .model)
        }
        if let l = link(tableId: tableId) {
            return (l.sqliteTableName, l.sqliteTableName, l.pgTableName, l.kind == .toOne ? .linkToOne : .linkList)
        }
        if let u = union(tableId: tableId) {
            return (u.name, u.sqliteTableName, u.pgTableName, .union)
        }
        if let g = geoList(tableId: tableId) {
            return (g.sqliteTableName, g.sqliteTableName, g.pgTableName, .geoList)
        }
        return nil
    }

    /// Validates all identifiers, uniqueness of table/column IDs, and column references.
    public func validate() throws {
        var seenTableIds = Set<UInt32>()
        var seenPgTableNames = Set<String>()

        func claimTable(id: UInt32, pgName: String) throws {
            try PostgresIdentifier.validate(pgName)
            guard seenTableIds.insert(id).inserted else {
                throw SchemaManifestError.duplicateTableId(id)
            }
            guard seenPgTableNames.insert(pgName).inserted else {
                throw SchemaManifestError.duplicateTableName(pgName)
            }
        }

        for model in models {
            try claimTable(id: model.tableId, pgName: model.pgTableName)

            var seenColIds = Set<UInt16>()
            var seenColNames = Set<String>()
            var validLogicalNames = Set<String>()

            for col in model.columns {
                guard col.id != 0 else {
                    throw SchemaManifestError.reservedColumnIdZero(model: model.name, column: col.name)
                }
                guard seenColIds.insert(col.id).inserted else {
                    throw SchemaManifestError.duplicateColumnId(model: model.name, columnId: col.id)
                }
                try PostgresIdentifier.validate(col.pgColumnName)
                guard seenColNames.insert(col.pgColumnName).inserted else {
                    throw SchemaManifestError.duplicateColumnName(model: model.name, column: col.pgColumnName)
                }
                if case .vector(let dim) = col.type {
                    guard dim > 0 && dim <= 16_000 else {
                        throw SchemaManifestError.invalidVectorDimensions(
                            model: model.name, column: col.name, dimensions: dim
                        )
                    }
                }
                validLogicalNames.insert(col.name)
                validLogicalNames.insert(col.pgColumnName)
            }

            for uq in model.uniqueConstraints {
                guard !uq.columns.isEmpty else {
                    throw SchemaManifestError.emptyUniqueConstraint(model: model.name)
                }
                for colName in uq.columns {
                    guard validLogicalNames.contains(colName) else {
                        throw SchemaManifestError.unknownUniqueColumn(model: model.name, column: colName)
                    }
                }
            }

            for link in model.links {
                try claimTable(id: link.tableId, pgName: link.pgTableName)
            }

            for geo in model.geoLists {
                try claimTable(id: geo.tableId, pgName: geo.pgTableName)
            }
        }

        for unionDesc in unions {
            try claimTable(id: unionDesc.tableId, pgName: unionDesc.pgTableName)
            var seenColIds = Set<UInt16>()
            var seenColNames = Set<String>()
            for col in unionDesc.payloadColumns {
                guard col.id != 0 else {
                    throw SchemaManifestError.reservedColumnIdZero(model: unionDesc.name, column: col.name)
                }
                guard seenColIds.insert(col.id).inserted else {
                    throw SchemaManifestError.duplicateColumnId(model: unionDesc.name, columnId: col.id)
                }
                try PostgresIdentifier.validate(col.pgColumnName)
                guard seenColNames.insert(col.pgColumnName).inserted else {
                    throw SchemaManifestError.duplicateColumnName(model: unionDesc.name, column: col.pgColumnName)
                }
            }
        }
    }

    /// Deterministic SHA-256 digest of the canonical schema structure (advertised in `HELLO`).
    public var schemaDigest: Data {
        var hasher = SHA256()
        func feed(_ string: String) {
            var len = UInt32(string.utf8.count).bigEndian
            withUnsafeBytes(of: &len) { hasher.update(bufferPointer: $0) }
            hasher.update(data: Data(string.utf8))
        }
        feed("lattice.schema.v2")
        feed("\(schemaVersion)")
        for model in models.sorted(by: { $0.tableId < $1.tableId }) {
            feed("M:\(model.tableId):\(model.name):\(model.pgTableName)")
            for col in model.columns.sorted(by: { $0.id < $1.id }) {
                feed("C:\(col.id):\(col.name):\(col.pgColumnName):\(col.type.canonicalTag):\(col.nullable)")
            }
            for uq in model.uniqueConstraints {
                feed("U:\(uq.columns.joined(separator: ","))")
            }
            for link in model.links.sorted(by: { $0.tableId < $1.tableId }) {
                feed("L:\(link.tableId):\(link.kind.rawValue):\(link.isVirtual):\(link.pgTableName)")
            }
            for geo in model.geoLists.sorted(by: { $0.tableId < $1.tableId }) {
                feed("G:\(geo.tableId):\(geo.pgTableName)")
            }
        }
        for u in unions.sorted(by: { $0.tableId < $1.tableId }) {
            feed("UN:\(u.tableId):\(u.name):\(u.pgTableName)")
            for col in u.payloadColumns.sorted(by: { $0.id < $1.id }) {
                feed("UC:\(col.id):\(col.name):\(col.type.canonicalTag)")
            }
        }
        return Data(hasher.finalize())
    }

    /// Produces the schema-interning dictionary advertised in `HELLO_ACK`.
    public func buildInternTable() -> WireV2InternTable {
        var entries: [WireV2InternTableEntry] = []
        for model in models.sorted(by: { $0.tableId < $1.tableId }) {
            var cols: [WireV2InternColumnEntry] = [
                WireV2InternColumnEntry(colId: 0, name: "scopeKey")
            ]
            for col in model.columns.sorted(by: { $0.id < $1.id }) {
                cols.append(WireV2InternColumnEntry(colId: UInt32(col.id), name: col.name))
            }
            entries.append(
                WireV2InternTableEntry(
                    tableId: model.tableId,
                    tableName: model.sqliteTableName,
                    kind: .model,
                    columns: cols
                )
            )
        }
        for link in allLinks.sorted(by: { $0.tableId < $1.tableId }) {
            entries.append(
                WireV2InternTableEntry(
                    tableId: link.tableId,
                    tableName: link.sqliteTableName,
                    kind: link.kind == .toOne ? .linkToOne : .linkList,
                    columns: []
                )
            )
        }
        for u in unions.sorted(by: { $0.tableId < $1.tableId }) {
            let cols = u.payloadColumns.sorted(by: { $0.id < $1.id }).map {
                WireV2InternColumnEntry(colId: UInt32($0.id), name: $0.name)
            }
            entries.append(
                WireV2InternTableEntry(
                    tableId: u.tableId,
                    tableName: u.sqliteTableName,
                    kind: .union,
                    columns: cols
                )
            )
        }
        for geo in allGeoLists.sorted(by: { $0.tableId < $1.tableId }) {
            entries.append(
                WireV2InternTableEntry(
                    tableId: geo.tableId,
                    tableName: geo.sqliteTableName,
                    kind: .geoList,
                    columns: []
                )
            )
        }
        return WireV2InternTable(tables: entries)
    }

    public func rhsTypeName(for tableId: UInt32) -> String? {
        guard tableId != 0 else { return nil }
        return model(tableId: tableId)?.sqliteTableName
    }

    public func rhsTypeId(for tableName: String?) -> UInt32 {
        guard let tableName, !tableName.isEmpty else { return 0 }
        return model(named: tableName)?.tableId ?? 0
    }
}
