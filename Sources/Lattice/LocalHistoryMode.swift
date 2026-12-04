import Foundation

/// Controls how Lattice records local `AuditLog` entries (Storage Epoch 10).
///
/// Network synchronization in Sync v2 uses `_lattice_sync_outbox_v2` (which
/// self-truncates to 0 rows on `ACK`) and never reads `AuditLog`. Local history
/// is decoupled from network sync so native stores stay bounded in disk size
/// without breaking cross-process observers or dirty-table cursors:
///
/// - `.none`: Disables `AuditLog` triggers completely (lowest write overhead;
///   ideal for single-context stores that do not need local cross-process
///   notifications).
/// - `.boundedHeaderRing(maxRows:)`: Default on native stores (`maxRows = 8_192`).
///   Writes header-only `AuditLog` rows (`changedFields = '{}'`, `< 80 B/row` =
///   ~640 KiB ceiling forever) while preserving `handle_cross_process_notification()`,
///   `changeHeaders`, and cross-process observation.
/// - `.fullAuditLog`: Legacy Sync v1 behavior writing full JSON `changedFields`
///   payloads.
public enum LocalHistoryMode: Sendable, Equatable, Hashable {
    /// Default row cap for ``boundedHeaderRing(maxRows:)`` (~640 KiB steady state).
    public static let defaultRingMaxRows: Int = 8_192

    /// Disable local `AuditLog` triggers completely.
    case none

    /// Maintain a bounded header-only `AuditLog` ring (`changedFields = '{}'`).
    /// Non-positive `maxRows` values fall back to ``defaultRingMaxRows``.
    case boundedHeaderRing(maxRows: Int = defaultRingMaxRows)

    /// Legacy Sync v1 full JSON `AuditLog` payload mode.
    case fullAuditLog

    /// Integer mode code matching `lattice::local_history_mode` in LatticeCore 4.0.
    internal var cxxModeCode: Int32 {
        switch self {
        case .none: return 0
        case .boundedHeaderRing: return 1
        case .fullAuditLog: return 2
        }
    }

    /// Ring row ceiling forwarded to `lattice::local_history_config`.
    internal var cxxMaxRows: Int64 {
        switch self {
        case .boundedHeaderRing(let maxRows):
            return Int64(maxRows > 0 ? maxRows : Self.defaultRingMaxRows)
        case .none, .fullAuditLog:
            return 0
        }
    }
}
