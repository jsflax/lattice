import Foundation
import XCTest
@testable import LatticeServerKit

final class SyncV2SQLiteBackendTests: XCTestCase {
    private func makeTestManifest() -> LatticeSchemaManifest {
        LatticeSchemaManifest(
            schemaVersion: 1,
            models: [
                LatticeModelDescriptor(
                    tableId: 1,
                    name: "Room",
                    columns: [
                        LatticeColumnDescriptor(id: 1, name: "code", type: .text, isIndexed: true),
                        LatticeColumnDescriptor(id: 2, name: "title", type: .text),
                        LatticeColumnDescriptor(id: 3, name: "count", type: .int64),
                        LatticeColumnDescriptor(id: 4, name: "archived", type: .bool),
                        LatticeColumnDescriptor(id: 5, name: "embedding", type: .vector(dimensions: 3)),
                        LatticeColumnDescriptor(id: 6, name: "bounds", type: .geoBounds),
                    ],
                    uniqueConstraints: [LatticeUniqueConstraint(columns: ["code"])],
                    links: [
                        LatticeLinkDescriptor(tableId: 10, ownerModel: "Room", propertyName: "parent", targetModel: "Room", kind: .toOne),
                        LatticeLinkDescriptor(tableId: 11, ownerModel: "Room", propertyName: "messages", targetModel: "ChatMessage", kind: .toMany),
                    ],
                    geoLists: [
                        LatticeGeoListDescriptor(tableId: 12, ownerModel: "Room", propertyName: "regions")
                    ]
                ),
                LatticeModelDescriptor(
                    tableId: 2,
                    name: "ChatMessage",
                    columns: [
                        LatticeColumnDescriptor(id: 1, name: "body", type: .text),
                        LatticeColumnDescriptor(id: 2, name: "createdAt", type: .timestamp),
                    ]
                ),
            ],
            unions: [
                LatticeUnionDescriptor(
                    tableId: 20,
                    name: "Attachment",
                    payloadColumns: [
                        LatticeColumnDescriptor(id: 1, name: "url", type: .text),
                        LatticeColumnDescriptor(id: 2, name: "sizeBytes", type: .int64),
                    ]
                )
            ]
        )
    }

    private func tempDBURL(name: String = UUID().uuidString) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("lattice-syncv2-tests", isDirectory: true)
            .appendingPathComponent("\(name).sqlite")
    }

    private func makeHLC(_ ms: UInt64, logical: UInt16 = 0) -> HLC {
        HLC(physicalMs: ms, logical: logical)
    }

    // MARK: - 3-Branch Catch-Up Gate (incl. >7d Pruned Changelog 0-Byte Quiet Reconnect)

    func testThreeBranchCatchUpGateAndPrunedQuietReconnect() async throws {
        let dbURL = tempDBURL(name: "catchup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dbURL) }

        let baseMs = HLCClock.systemUnixMs()
        let backend = try SQLiteSyncV2Backend(fileURL: dbURL, manifest: makeTestManifest())
        defer { Task { await backend.close() } }

        let tenant = UUID()
        let scope = "room:quiet-7d"
        let r1 = UUID()
        let r2 = UUID()
        let r3 = UUID()

        // Commit 3 transactions (head_seq = 1, 2, 3)
        for (idx, gid) in [(1, r1), (2, r2), (3, r3)] {
            let h = makeHLC(baseMs + UInt64(idx))
            let res = try await backend.applyUploadTransaction(
                SyncV2UploadRequest(
                    tenantId: tenant,
                    txId: UInt64(idx),
                    scopeKey: scope,
                    txHLC: h,
                    originActor: 0xAA,
                    instructions: [
                        .insertObject(tableId: 1, globalId: gid, hlc: h, actorHash: 0xAA, columns: [
                            WireV2ColumnUpdate(colId: 1, value: .string("code-\(idx)"), colHLC: h, actorHash: 0xAA),
                            WireV2ColumnUpdate(colId: 2, value: .string("Room \(idx)"), colHLC: h, actorHash: 0xAA),
                            WireV2ColumnUpdate(colId: 3, value: .int64(Int64(idx * 10)), colHLC: h, actorHash: 0xAA),
                        ])
                    ]
                )
            )
            guard case .ack(let txId, let seq, _, _) = res else {
                return XCTFail("Expected ACK, got \(res)")
            }
            XCTAssertEqual(txId, UInt64(idx))
            XCTAssertEqual(seq, Int64(idx))
        }

        // Branch 2: client at seq=1 catches up contiguously with seq 2, 3
        let branch2 = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scope, clientSeq: 1)
        )
        guard case .incrementalCatchUp(let wm2, let entries) = branch2 else {
            return XCTFail("Expected incrementalCatchUp, got \(branch2)")
        }
        XCTAssertEqual(wm2, 3)
        XCTAssertEqual(entries.map(\.scopeSeq), [2, 3])

        // Branch 3a: cold client (client_seq == 0) receives atomic snapshot bootstrap with 3 live rows
        let branch3Cold = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scope, clientSeq: 0),
            chunkSize: 2
        )
        guard case .snapshotBootstrap(let snap) = branch3Cold else {
            return XCTFail("Expected snapshotBootstrap, got \(branch3Cold)")
        }
        XCTAssertEqual(snap.watermarkSeq, 3)
        XCTAssertEqual(snap.estimatedRows, 3)
        XCTAssertEqual(snap.chunks.count, 2) // 2 + 1
        XCTAssertEqual(snap.chunks.flatMap { $0 }.count, 3)

        // Simulate >7d changelog prune removing ALL changelog rows while keeping lattice_scope_heads = 3!
        let pruned = try await backend.pruneChangelog(olderThan: Date().addingTimeInterval(3600))
        XCTAssertEqual(pruned, 3)
        let retainedAfterPrune = try await backend.retainedChangelogCount(tenantId: tenant, scopeKey: scope)
        XCTAssertEqual(retainedAfterPrune, 0)

        // Branch 1: quiet scope current (client_seq == head_seq == 3) STILL returns streamCurrent (0 bytes!)
        let branch1Pruned = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scope, clientSeq: 3)
        )
        XCTAssertEqual(branch1Pruned, .streamCurrent(watermarkSeq: 3))

        // Branch 3b: lagging client (client_seq == 1) when seq 2..3 were pruned falls back to snapshotBootstrap!
        let branch3Gap = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scope, clientSeq: 1)
        )
        guard case .snapshotBootstrap(let gapSnap) = branch3Gap else {
            return XCTFail("Expected snapshotBootstrap after prune gap, got \(branch3Gap)")
        }
        XCTAssertEqual(gapSnap.watermarkSeq, 3)
        XCTAssertEqual(gapSnap.chunks.flatMap { $0 }.count, 3)

        // Branch 3c: rewound/ahead client (client_seq == 99 > head_seq == 3) falls back to snapshotBootstrap!
        let branch3Ahead = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scope, clientSeq: 99)
        )
        guard case .snapshotBootstrap(let aheadSnap) = branch3Ahead else {
            return XCTFail("Expected snapshotBootstrap for ahead client, got \(branch3Ahead)")
        }
        XCTAssertEqual(aheadSnap.watermarkSeq, 3)
    }

    // MARK: - Concurrent WAL MVCC Bootstrap + Live Writers

    func testConcurrentBootstrapAndLiveWritersMVCCSnapshotIsolation() async throws {
        let dbURL = tempDBURL(name: "mvcc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dbURL) }

        let baseMs = HLCClock.systemUnixMs()
        let backend = try SQLiteSyncV2Backend(fileURL: dbURL, manifest: makeTestManifest())
        defer { Task { await backend.close() } }

        let tenant = UUID()
        let scope = "room:concurrent"
        let r1 = UUID()
        let r2 = UUID()
        let r3 = UUID()

        // Seed 2 initial rows (head_seq = 2)
        for (i, gid) in [(1, r1), (2, r2)] {
            let h = makeHLC(baseMs + UInt64(i))
            _ = try await backend.applyUploadTransaction(
                SyncV2UploadRequest(
                    tenantId: tenant,
                    txId: UInt64(i),
                    scopeKey: scope,
                    txHLC: h,
                    originActor: 1,
                    instructions: [
                        .insertObject(tableId: 1, globalId: gid, hlc: h, actorHash: 1, columns: [
                            WireV2ColumnUpdate(colId: 1, value: .string("c-\(i)"), colHLC: h, actorHash: 1),
                            WireV2ColumnUpdate(colId: 2, value: .string("v1-\(i)"), colHLC: h, actorHash: 1),
                        ])
                    ]
                )
            )
        }

        // Install deterministic hook that fires AFTER reader pins WAL snapshot at head_seq = 2
        // and performs 3 concurrent commits on writerDB (updating r1, erasing r2, inserting r3 -> head_seq = 5).
        backend._onSnapshotHeadReadForTesting.withLockedValue { slot in
            slot = { readScope, headSeq in
                guard readScope == scope, headSeq == 2 else { return }
                let h3 = HLC(physicalMs: baseMs + 10)
                _ = try? await backend.applyUploadTransaction(
                    SyncV2UploadRequest(
                        tenantId: tenant, txId: 3, scopeKey: scope, txHLC: h3, originActor: 2,
                        instructions: [
                            .updateColumns(tableId: 1, globalId: r1, columns: [
                                WireV2ColumnUpdate(colId: 2, value: .string("MUTATED-AFTER-SNAP"), colHLC: h3, actorHash: 2)
                            ])
                        ]
                    )
                )
                let h4 = HLC(physicalMs: baseMs + 11)
                _ = try? await backend.applyUploadTransaction(
                    SyncV2UploadRequest(
                        tenantId: tenant, txId: 4, scopeKey: scope, txHLC: h4, originActor: 2,
                        instructions: [.eraseObject(tableId: 1, globalId: r2, deletedHLC: h4, actorHash: 2)]
                    )
                )
                let h5 = HLC(physicalMs: baseMs + 12)
                _ = try? await backend.applyUploadTransaction(
                    SyncV2UploadRequest(
                        tenantId: tenant, txId: 5, scopeKey: scope, txHLC: h5, originActor: 2,
                        instructions: [
                            .insertObject(tableId: 1, globalId: r3, hlc: h5, actorHash: 2, columns: [
                                WireV2ColumnUpdate(colId: 1, value: .string("c-3"), colHLC: h5, actorHash: 2),
                                WireV2ColumnUpdate(colId: 2, value: .string("POST-SNAP-ROW"), colHLC: h5, actorHash: 2),
                            ])
                        ]
                    )
                )
            }
        }
        defer { backend._onSnapshotHeadReadForTesting.withLockedValue { $0 = nil } }

        let decision = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scope, clientSeq: 0)
        )
        guard case .snapshotBootstrap(let snap) = decision else {
            return XCTFail("Expected snapshotBootstrap, got \(decision)")
        }

        // Snapshot MUST reflect exact frozen WAL point at watermarkSeq = 2!
        XCTAssertEqual(snap.watermarkSeq, 2)
        let instrs = snap.chunks.flatMap { $0 }
        XCTAssertEqual(instrs.count, 2, "Snapshot must contain only pre-write r1 and r2, never post-snap r3")

        var titlesById: [UUID: String] = [:]
        for instr in instrs {
            if case .insertObject(1, let gid, _, _, let cols) = instr,
               let titleCol = cols.first(where: { $0.colId == 2 }),
               case .string(let title) = titleCol.value {
                titlesById[gid] = title
            }
        }
        XCTAssertEqual(titlesById[r1], "v1-1", "Concurrent update must not leak into frozen snapshot")
        XCTAssertEqual(titlesById[r2], "v1-2", "Concurrent erase must not leak into frozen snapshot")
        XCTAssertNil(titlesById[r3], "Concurrent insert must not leak into frozen snapshot")

        // Authoritative head_seq is now 5, and observeScopeEvents(afterSeq: 2) delivers seqs 3, 4, 5 seamlessly!
        let currentHead = try await backend.scopeHeadSeq(tenantId: tenant, scopeKey: scope)
        XCTAssertEqual(currentHead, 5)

        let liveStream = await backend.observeScopeEvents(tenantId: tenant, scopeKey: scope, afterSeq: snap.watermarkSeq)
        var receivedSeqs: [Int64] = []
        for await ev in liveStream {
            if case .transaction(let entry) = ev {
                receivedSeqs.append(entry.scopeSeq)
                if receivedSeqs.count == 3 { break }
            }
        }
        XCTAssertEqual(receivedSeqs, [3, 4, 5])
    }

    // MARK: - Per-Column HLC LWW, Delete-Wins, Resurrection, SetLink, LinkList, Union, GeoList, ScopeMove & CAS

    func testPerColumnHLCDeleteWinsAndResurrection() async throws {
        let baseMs = HLCClock.systemUnixMs()
        let backend = try SQLiteSyncV2Backend(path: ":memory:", manifest: makeTestManifest())
        defer { Task { await backend.close() } }

        let tenant = UUID()
        let scope = "room:hlc"
        let gid = UUID()

        let h10 = makeHLC(baseMs + 10)
        let h20 = makeHLC(baseMs + 20)
        let h25 = makeHLC(baseMs + 25)
        let h30 = makeHLC(baseMs + 30)
        let h40 = makeHLC(baseMs + 40)

        // 1. Insert at h10
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 1, scopeKey: scope, txHLC: h10, originActor: 1,
            instructions: [
                .insertObject(tableId: 1, globalId: gid, hlc: h10, actorHash: 1, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("r-code"), colHLC: h10, actorHash: 1),
                    WireV2ColumnUpdate(colId: 2, value: .string("orig-title"), colHLC: h10, actorHash: 1),
                    WireV2ColumnUpdate(colId: 3, value: .int64(1), colHLC: h10, actorHash: 1),
                    WireV2ColumnUpdate(colId: 4, value: .bool(false), colHLC: h10, actorHash: 1),
                    WireV2ColumnUpdate(colId: 5, value: .float32Vector([0.25, -0.5, 1.0]), colHLC: h10, actorHash: 1),
                    WireV2ColumnUpdate(colId: 6, value: .geoBounds(GeoBoundsValue(minLat: 1, maxLat: 2, minLon: 3, maxLon: 4)), colHLC: h10, actorHash: 1),
                ])
            ]
        ))

        // 2. Concurrent disjoint column updates + tie-break on same HLC by higher actorHash (200 > 100)
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 2, scopeKey: scope, txHLC: h20, originActor: 200,
            instructions: [
                .updateColumns(tableId: 1, globalId: gid, columns: [
                    WireV2ColumnUpdate(colId: 2, value: .string("winner-actor-200"), colHLC: h20, actorHash: 200)
                ])
            ]
        ))
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 3, scopeKey: scope, txHLC: h20, originActor: 100,
            instructions: [
                .updateColumns(tableId: 1, globalId: gid, columns: [
                    WireV2ColumnUpdate(colId: 2, value: .string("loser-actor-100"), colHLC: h20, actorHash: 100),
                    WireV2ColumnUpdate(colId: 3, value: .int64(99), colHLC: h20, actorHash: 100),
                ])
            ]
        ))

        // Verify per-column merge: col 2 kept actor 200's value, col 3 accepted actor 100's value!
        let snapAfterMerge = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scope, clientSeq: 0)
        )
        guard case .snapshotBootstrap(let s1) = snapAfterMerge,
              case .insertObject(1, gid, _, _, let mergedCols) = s1.chunks.flatMap({ $0 }).first else {
            return XCTFail("Expected single merged InsertObject")
        }
        let colMap1 = Dictionary(uniqueKeysWithValues: mergedCols.map { ($0.colId, $0.value) })
        XCTAssertEqual(colMap1[2], .string("winner-actor-200"))
        XCTAssertEqual(colMap1[3], .int64(99))
        XCTAssertEqual(colMap1[5], .float32Vector([0.25, -0.5, 1.0]))
        XCTAssertEqual(colMap1[6], .geoBounds(GeoBoundsValue(minLat: 1, maxLat: 2, minLon: 3, maxLon: 4)))

        // 3. Delete-Wins: EraseObject(h25) tombstones row; partial UpdateColumns(h30) MUST NOT resurrect!
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 4, scopeKey: scope, txHLC: h25, originActor: 1,
            instructions: [.eraseObject(tableId: 1, globalId: gid, deletedHLC: h25, actorHash: 1)]
        ))
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 5, scopeKey: scope, txHLC: h30, originActor: 300,
            instructions: [
                .updateColumns(tableId: 1, globalId: gid, columns: [
                    WireV2ColumnUpdate(colId: 2, value: .string("zombie"), colHLC: h30, actorHash: 300)
                ])
            ]
        ))
        let snapDeleted = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scope, clientSeq: 0)
        )
        guard case .snapshotBootstrap(let s2) = snapDeleted else { return XCTFail() }
        XCTAssertEqual(s2.chunks.flatMap { $0 }.count, 0, "Delete-Wins must block partial UpdateColumns resurrection")

        // 4. Full InsertObject(h40 > h25) resurrects cleanly without leaking stale pre-delete columns (col 3 omitted -> null)
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 6, scopeKey: scope, txHLC: h40, originActor: 1,
            instructions: [
                .insertObject(tableId: 1, globalId: gid, hlc: h40, actorHash: 1, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("r-code"), colHLC: h40, actorHash: 1),
                    WireV2ColumnUpdate(colId: 2, value: .string("resurrected"), colHLC: h40, actorHash: 1),
                ])
            ]
        ))
        let snapResurrected = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scope, clientSeq: 0)
        )
        guard case .snapshotBootstrap(let s3) = snapResurrected,
              case .insertObject(1, gid, _, _, let resCols) = s3.chunks.flatMap({ $0 }).first else {
            return XCTFail("Expected resurrected InsertObject")
        }
        let colMap3 = Dictionary(uniqueKeysWithValues: resCols.map { ($0.colId, $0.value) })
        XCTAssertEqual(colMap3[2], .string("resurrected"))
        XCTAssertEqual(colMap3[3], .null, "Resurrection must clear stale pre-delete fields")
    }

    func testSetLinkLWWLinkListFractionalOrdUnionGeoListScopeMoveAndCAS() async throws {
        let baseMs = HLCClock.systemUnixMs()
        let backend = try SQLiteSyncV2Backend(path: ":memory:", manifest: makeTestManifest())
        defer { Task { await backend.close() } }

        let tenant = UUID()
        let scopeA = "room:A"
        let scopeB = "room:B"
        let roomA = UUID()
        let parent1 = UUID()
        let parent2 = UUID()
        let msg1 = UUID()
        let msg2 = UUID()
        let link1 = UUID()
        let link2 = UUID()
        let unionId = UUID()

        let h1 = makeHLC(baseMs + 1)
        let h2 = makeHLC(baseMs + 2)
        let h3 = makeHLC(baseMs + 3)

        // Seed Room + SetLink + LinkList + Union + GeoList
        let res1 = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 1, scopeKey: scopeA, txHLC: h1, originActor: 10,
            instructions: [
                .insertObject(tableId: 1, globalId: roomA, hlc: h1, actorHash: 10, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("unique-1"), colHLC: h1, actorHash: 10),
                    WireV2ColumnUpdate(colId: 2, value: .string("Alpha"), colHLC: h1, actorHash: 10),
                    WireV2ColumnUpdate(colId: 3, value: .int64(1), colHLC: h1, actorHash: 10),
                ]),
                .setLink(linkTableId: 10, lhs: roomA, rhs: parent1, rhsTypeId: 1, hlc: h1, actorHash: 10),
                .linkListInsert(linkTableId: 11, globalId: link1, lhs: roomA, rhs: msg1, rhsTypeId: 2, ord: "V", hlc: h1, actorHash: 10),
                .linkListInsert(linkTableId: 11, globalId: link2, lhs: roomA, rhs: msg2, rhsTypeId: 2, ord: "B", hlc: h1, actorHash: 10),
                .unionUpsert(unionTableId: 20, globalId: unionId, caseTag: "file", hlc: h1, actorHash: 10, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("https://ex/a"), colHLC: h1, actorHash: 10),
                    WireV2ColumnUpdate(colId: 2, value: .int64(512), colHLC: h1, actorHash: 10),
                ]),
                .geoListReplace(geoTableId: 12, parentId: roomA, hlc: h1, actorHash: 10, boxes: [
                    GeoBoundsValue(minLat: 10, maxLat: 11, minLon: 20, maxLon: 21)
                ]),
            ]
        ))
        guard case .ack = res1 else { return XCTFail("Expected ACK, got \(res1)") }

        // SetLink LWW: newer h2 overwrites parent1 -> parent2; stale h1 cannot revert it!
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 2, scopeKey: scopeA, txHLC: h2, originActor: 10,
            instructions: [
                .setLink(linkTableId: 10, lhs: roomA, rhs: parent2, rhsTypeId: 1, hlc: h2, actorHash: 10),
                .linkListMove(linkTableId: 11, globalId: link1, lhs: roomA, newOrd: "1", hlc: h2, actorHash: 10),
            ]
        ))
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 3, scopeKey: scopeA, txHLC: h1, originActor: 999,
            instructions: [
                .setLink(linkTableId: 10, lhs: roomA, rhs: parent1, rhsTypeId: 1, hlc: h1, actorHash: 999),
            ]
        ))

        // Verify AssertCondition CAS failure rolls back completely
        let casFail = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 4, scopeKey: scopeA, txHLC: h3, originActor: 10,
            instructions: [
                .assertCondition(tableId: 1, globalId: roomA, colId: 3, expectedValue: .int64(999)), // actual is 1!
                .updateColumns(tableId: 1, globalId: roomA, columns: [
                    WireV2ColumnUpdate(colId: 2, value: .string("SHOULD-ROLLBACK"), colHLC: h3, actorHash: 10)
                ]),
            ]
        ))
        guard case .nack(4, .casConflict, _) = casFail else {
            return XCTFail("Expected NACK(.casConflict), got \(casFail)")
        }

        // Verify AssertCondition CAS success commits atomically
        let casOK = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 5, scopeKey: scopeA, txHLC: h3, originActor: 10,
            instructions: [
                .assertCondition(tableId: 1, globalId: roomA, colId: 3, expectedValue: .int64(1)),
                .updateColumns(tableId: 1, globalId: roomA, columns: [
                    WireV2ColumnUpdate(colId: 3, value: .int64(2), colHLC: h3, actorHash: 10)
                ]),
            ]
        ))
        guard case .ack = casOK else { return XCTFail("Expected ACK on matching CAS, got \(casOK)") }

        // Scoped partial UNIQUE violation in same scope -> NACK(.casConflict); same code in scopeB succeeds!
        let dupSameScope = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 6, scopeKey: scopeA, txHLC: h3, originActor: 10,
            instructions: [
                .insertObject(tableId: 1, globalId: UUID(), hlc: h3, actorHash: 10, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("unique-1"), colHLC: h3, actorHash: 10),
                ])
            ]
        ))
        guard case .nack(6, .casConflict, _) = dupSameScope else {
            return XCTFail("Expected NACK(.casConflict) on same-scope unique duplicate, got \(dupSameScope)")
        }
        let sameCodeDiffScope = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 7, scopeKey: scopeB, txHLC: h3, originActor: 10,
            instructions: [
                .insertObject(tableId: 1, globalId: UUID(), hlc: h3, actorHash: 10, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("unique-1"), colHLC: h3, actorHash: 10),
                ])
            ]
        ))
        guard case .ack = sameCodeDiffScope else {
            return XCTFail("Expected ACK for same unique key in different scope, got \(sameCodeDiffScope)")
        }

        // Verify LinkList ordering ("0" < "B" after LinkListMove), SetLink target == parent2, and CAS update == 2
        let snapA = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scopeA, clientSeq: 0)
        )
        guard case .snapshotBootstrap(let sA) = snapA else { return XCTFail() }
        let instrsA = sA.chunks.flatMap { $0 }

        var linkListOrder: [UUID] = []
        var setLinkTarget: UUID?
        var roomCountVal: Int64?
        for instr in instrsA {
            switch instr {
            case .insertObject(1, roomA, _, _, let cols):
                if case .int64(let c) = cols.first(where: { $0.colId == 3 })?.value { roomCountVal = c }
            case .setLink(10, roomA, let rhs, _, _, _):
                setLinkTarget = rhs
            case .linkListInsert(11, let lid, roomA, _, _, _, _, _):
                linkListOrder.append(lid)
            default:
                break
            }
        }
        XCTAssertEqual(roomCountVal, 2)
        XCTAssertEqual(setLinkTarget, parent2)
        XCTAssertEqual(linkListOrder, [link1, link2], "LinkListMove to ord '1' must place link1 before link2 ('B')")

        // Scope Move: update roomA's scopeKey from scopeA -> scopeC!
        let scopeC = "room:C"
        let h4 = makeHLC(baseMs + 4)
        let moveRes = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 8, scopeKey: scopeA, txHLC: h4, originActor: 10,
            instructions: [
                .updateColumns(tableId: 1, globalId: roomA, columns: [
                    WireV2ColumnUpdate(colId: 0, value: .string(scopeC), colHLC: h4, actorHash: 10)
                ])
            ]
        ))
        guard case .ack(_, let seqA, _, let secondarySeqs) = moveRes else {
            return XCTFail("Expected ACK on scope move, got \(moveRes)")
        }
        XCTAssertGreaterThan(seqA, 0)
        XCTAssertEqual(secondarySeqs[scopeC], 1)

        // Verify scopeA received ScopeExit and scopeC received hydrated ScopeEnter (including outgoing links & geo!)
        let catchA = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scopeA, clientSeq: seqA - 1)
        )
        guard case .incrementalCatchUp(_, let entriesA) = catchA,
              let decodedExit = try entriesA.first?.decodeInstructions().first,
              case .scopeExit(1, roomA, scopeC, _, _) = decodedExit else {
            return XCTFail("Expected ScopeExit on scopeA changelog")
        }

        let catchC = try await backend.subscribeOrCatchUp(
            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: scopeC, clientSeq: 0)
        )
        guard case .snapshotBootstrap(let snapC) = catchC else { return XCTFail() }
        // roomA + setLink + 2 linkList rows + geoList migrated cleanly into scopeC!
        let cInstrs = snapC.chunks.flatMap { $0 }
        XCTAssertTrue(cInstrs.contains(where: { if case .insertObject(1, roomA, _, _, _) = $0 { return true }; return false }))
        XCTAssertTrue(cInstrs.contains(where: { if case .setLink(10, roomA, parent2, _, _, _) = $0 { return true }; return false }))
        XCTAssertTrue(cInstrs.contains(where: { if case .geoListReplace(12, roomA, _, _, _) = $0 { return true }; return false }))
    }

    func testSixPermutationConvergenceMultiTenantIsolationAndClockSkewRejection() async throws {
        let baseMs = HLCClock.systemUnixMs()
        let gid = UUID()
        let tenantA = UUID()
        let tenantB = UUID()
        let scope = "room:conv"

        let h1 = makeHLC(baseMs + 10)
        let h2 = makeHLC(baseMs + 20)
        let h3 = makeHLC(baseMs + 20) // Same HLC as h2; actorHash 300 > 200 breaks tie deterministically

        let ops: [(UInt64, HLC, UInt32, WireV2Instruction)] = [
            (1, h1, 100, .insertObject(tableId: 1, globalId: gid, hlc: h1, actorHash: 100, columns: [
                WireV2ColumnUpdate(colId: 1, value: .string("k"), colHLC: h1, actorHash: 100),
                WireV2ColumnUpdate(colId: 2, value: .string("from-100"), colHLC: h1, actorHash: 100),
                WireV2ColumnUpdate(colId: 3, value: .int64(1), colHLC: h1, actorHash: 100),
            ])),
            (2, h2, 200, .insertObject(tableId: 1, globalId: gid, hlc: h2, actorHash: 200, columns: [
                WireV2ColumnUpdate(colId: 1, value: .string("k"), colHLC: h1, actorHash: 100),
                WireV2ColumnUpdate(colId: 2, value: .string("from-200"), colHLC: h2, actorHash: 200),
                WireV2ColumnUpdate(colId: 3, value: .int64(2), colHLC: h2, actorHash: 200),
            ])),
            (3, h3, 300, .insertObject(tableId: 1, globalId: gid, hlc: h3, actorHash: 300, columns: [
                WireV2ColumnUpdate(colId: 1, value: .string("k"), colHLC: h1, actorHash: 100),
                WireV2ColumnUpdate(colId: 2, value: .string("from-300"), colHLC: h3, actorHash: 300),
                WireV2ColumnUpdate(colId: 3, value: .int64(3), colHLC: h1, actorHash: 100), // older colHLC loses to h2!
            ])),
        ]

        let permutations = [
            [0, 1, 2], [0, 2, 1], [1, 0, 2],
            [1, 2, 0], [2, 0, 1], [2, 1, 0],
        ]

        for perm in permutations {
            let backend = try SQLiteSyncV2Backend(path: ":memory:", manifest: makeTestManifest())
            for (step, idx) in perm.enumerated() {
                let (_, hlc, actor, instr) = ops[idx]
                let res = try await backend.applyUploadTransaction(SyncV2UploadRequest(
                    tenantId: tenantA, txId: UInt64(step + 1), scopeKey: scope, txHLC: hlc, originActor: actor, instructions: [instr]
                ))
                guard case .ack = res else { return XCTFail("Expected ACK in permutation \(perm)") }
            }
            let snap = try await backend.subscribeOrCatchUp(SyncV2SubscribeRequest(tenantId: tenantA, scopeKey: scope, clientSeq: 0))
            guard case .snapshotBootstrap(let s) = snap,
                  case .insertObject(1, gid, _, _, let cols) = s.chunks.flatMap({ $0 }).first else {
                return XCTFail("Expected converged row for permutation \(perm)")
            }
            let map = Dictionary(uniqueKeysWithValues: cols.map { ($0.colId, $0.value) })
            XCTAssertEqual(map[2], .string("from-300"), "Perm \(perm): actor 300 wins col 2 tie at h20")
            XCTAssertEqual(map[3], .int64(2), "Perm \(perm): h20 actor 200 beats older h10 on col 3")
            await backend.close()
        }

        // Multi-tenant isolation + clock skew rejection + streamBootstrap
        let backend = try SQLiteSyncV2Backend(path: ":memory:", manifest: makeTestManifest())
        defer { Task { await backend.close() } }

        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenantA, txId: 1, scopeKey: scope, txHLC: h1, originActor: 1,
            instructions: [
                .insertObject(tableId: 1, globalId: gid, hlc: h1, actorHash: 1, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("shared-code"), colHLC: h1, actorHash: 1),
                    WireV2ColumnUpdate(colId: 2, value: .string("Tenant A"), colHLC: h1, actorHash: 1),
                ])
            ]
        ))
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenantB, txId: 1, scopeKey: scope, txHLC: h1, originActor: 2,
            instructions: [
                .insertObject(tableId: 1, globalId: gid, hlc: h1, actorHash: 2, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("shared-code"), colHLC: h1, actorHash: 2),
                    WireV2ColumnUpdate(colId: 2, value: .string("Tenant B"), colHLC: h1, actorHash: 2),
                ])
            ]
        ))

        var framesB: [WireV2Frame] = []
        for try await frame in backend.streamBootstrap(tenantId: tenantB, scopeKey: scope, chunkSize: 16) {
            framesB.append(frame)
        }
        XCTAssertEqual(framesB.count, 3) // BEGIN, CHUNK(0), END
        if case .bootstrapChunk(scope, 0, let bInstrs) = framesB[1].payload,
           case .insertObject(1, gid, _, _, let colsB) = bInstrs.first {
            XCTAssertEqual(colsB.first(where: { $0.colId == 2 })?.value, .string("Tenant B"))
        } else {
            XCTFail("Expected Tenant B row from streamBootstrap")
        }

        // Excessive future drift (> +300_000 ms) rejected with NACK(.policy)
        let futureHLC = HLC(physicalMs: HLCClock.systemUnixMs() + 600_000)
        let skewRes = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenantA, txId: 99, scopeKey: scope, txHLC: futureHLC, originActor: 1, instructions: []
        ))
        guard case .nack(99, .policy, _) = skewRes else {
            return XCTFail("Expected NACK(.policy) for future clock skew, got \(skewRes)")
        }
    }

    // MARK: - Verifier Audit Regressions (#44 Findings 1-5)

    func testAuditRegressions_CrossScopeIsolationHLCPoisoningOmittedColsScopeInstrsAndLinkListResurrection() async throws {
        let baseMs = HLCClock.systemUnixMs()
        let backend = try SQLiteSyncV2Backend(path: ":memory:", manifest: makeTestManifest())
        defer { Task { await backend.close() } }

        let tenant = UUID()
        let victimScope = "room:secret"
        let attackerScope = "room:attacker"
        let victimId = UUID()
        let linkId = UUID()
        let msgId = UUID()
        let unionId = UUID()

        let h10 = makeHLC(baseMs + 10)
        let h15 = makeHLC(baseMs + 15)
        let h18 = makeHLC(baseMs + 18)
        let h20 = makeHLC(baseMs + 20)

        // Seed victim row + links + union + geolist in room:secret
        let seed = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 1, scopeKey: victimScope, txHLC: h10, originActor: 1,
            instructions: [
                .insertObject(tableId: 1, globalId: victimId, hlc: h10, actorHash: 1, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("sec-1"), colHLC: h10, actorHash: 1),
                    WireV2ColumnUpdate(colId: 2, value: .string("Top Secret"), colHLC: h10, actorHash: 1),
                    WireV2ColumnUpdate(colId: 3, value: .int64(777), colHLC: h10, actorHash: 1),
                ]),
                .setLink(linkTableId: 10, lhs: victimId, rhs: msgId, rhsTypeId: 2, hlc: h10, actorHash: 1),
                .linkListInsert(linkTableId: 11, globalId: linkId, lhs: victimId, rhs: msgId, rhsTypeId: 2, ord: "A", hlc: h10, actorHash: 1),
                .unionUpsert(unionTableId: 20, globalId: unionId, caseTag: "priv", hlc: h10, actorHash: 1, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("secret-url"), colHLC: h10, actorHash: 1)
                ]),
                .geoListReplace(geoTableId: 12, parentId: victimId, hlc: h10, actorHash: 1, boxes: [
                    GeoBoundsValue(minLat: 1, maxLat: 2, minLon: 3, maxLon: 4)
                ]),
            ]
        ))
        guard case .ack = seed else { return XCTFail("Seed failed: \(seed)") }

        // Finding #1: Cross-scope steal, update, erase, insert-teleport, side-table tamper, and CAS read oracle ALL blocked!
        let stealAttempt = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 2, scopeKey: attackerScope, txHLC: h20, originActor: 9,
            instructions: [
                .updateColumns(tableId: 1, globalId: victimId, columns: [
                    WireV2ColumnUpdate(colId: 0, value: .string(attackerScope), colHLC: h20, actorHash: 9)
                ])
            ]
        ))
        guard case .nack(2, .policy, _) = stealAttempt else {
            return XCTFail("Expected NACK(.policy) on cross-scope steal, got \(stealAttempt)")
        }

        let crossErase = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 3, scopeKey: attackerScope, txHLC: h20, originActor: 9,
            instructions: [.eraseObject(tableId: 1, globalId: victimId, deletedHLC: h20, actorHash: 9)]
        ))
        guard case .nack(3, .policy, _) = crossErase else {
            return XCTFail("Expected NACK(.policy) on cross-scope erase, got \(crossErase)")
        }

        let crossTeleport = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 4, scopeKey: attackerScope, txHLC: h20, originActor: 9,
            instructions: [
                .insertObject(tableId: 1, globalId: victimId, hlc: h20, actorHash: 9, columns: [
                    WireV2ColumnUpdate(colId: 2, value: .string("hijacked"), colHLC: h20, actorHash: 9)
                ])
            ]
        ))
        guard case .nack(4, .policy, _) = crossTeleport else {
            return XCTFail("Expected NACK(.policy) on cross-scope InsertObject teleport, got \(crossTeleport)")
        }

        let crossLink = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 5, scopeKey: attackerScope, txHLC: h20, originActor: 9,
            instructions: [.setLink(linkTableId: 10, lhs: victimId, rhs: nil, rhsTypeId: 0, hlc: h20, actorHash: 9)]
        ))
        guard case .nack(5, .policy, _) = crossLink else {
            return XCTFail("Expected NACK(.policy) on cross-scope SetLink, got \(crossLink)")
        }

        let crossUnion = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 6, scopeKey: attackerScope, txHLC: h20, originActor: 9,
            instructions: [.unionUpsert(unionTableId: 20, globalId: unionId, caseTag: "pwn", hlc: h20, actorHash: 9, columns: [])]
        ))
        guard case .nack(6, .policy, _) = crossUnion else {
            return XCTFail("Expected NACK(.policy) on cross-scope UnionUpsert, got \(crossUnion)")
        }

        let crossGeo = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 7, scopeKey: attackerScope, txHLC: h20, originActor: 9,
            instructions: [.geoListReplace(geoTableId: 12, parentId: victimId, hlc: h20, actorHash: 9, boxes: [])]
        ))
        guard case .nack(7, .policy, _) = crossGeo else {
            return XCTFail("Expected NACK(.policy) on cross-scope GeoListReplace, got \(crossGeo)")
        }

        // CAS read oracle probe for TRUE value (777) in victimScope from attackerScope MUST fail with casConflict (same as missing row!)
        let casProbe = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 8, scopeKey: attackerScope, txHLC: h20, originActor: 9,
            instructions: [.assertCondition(tableId: 1, globalId: victimId, colId: 3, expectedValue: .int64(777))]
        ))
        guard case .nack(8, .casConflict, _) = casProbe else {
            return XCTFail("Expected NACK(.casConflict) blocking cross-scope CAS oracle, got \(casProbe)")
        }

        // Finding #2: Per-column/per-instruction HLC future poisoning & bit-63 corruption rejected even with valid txHLC!
        let year3000HLC = makeHLC(baseMs + 10_000_000)
        let poisonedCol = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 9, scopeKey: victimScope, txHLC: h20, originActor: 1,
            instructions: [
                .updateColumns(tableId: 1, globalId: victimId, columns: [
                    WireV2ColumnUpdate(colId: 2, value: .string("bricked"), colHLC: year3000HLC, actorHash: 1)
                ])
            ]
        ))
        guard case .nack(9, .policy, _) = poisonedCol else {
            return XCTFail("Expected NACK(.policy) for poisoned future colHLC, got \(poisonedCol)")
        }

        let bit63HLC = HLC(rawValue: (UInt64(1) << 63) | h20.rawValue)
        let poisonedErase = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 10, scopeKey: victimScope, txHLC: h20, originActor: 1,
            instructions: [.eraseObject(tableId: 1, globalId: victimId, deletedHLC: bit63HLC, actorHash: 1)]
        ))
        guard case .nack(10, .policy, _) = poisonedErase else {
            return XCTFail("Expected NACK(.policy) for bit-63-set deletedHLC, got \(poisonedErase)")
        }

        // Finding #3: Non-resurrecting InsertObject with omitted column MUST NOT stomp live col 3 (`777`) with NULL!
        let partialInsert = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 11, scopeKey: victimScope, txHLC: h20, originActor: 2,
            instructions: [
                .insertObject(tableId: 1, globalId: victimId, hlc: h20, actorHash: 2, columns: [
                    WireV2ColumnUpdate(colId: 2, value: .string("Updated Title"), colHLC: h20, actorHash: 2)
                ])
            ]
        ))
        guard case .ack = partialInsert else { return XCTFail("Expected ACK, got \(partialInsert)") }
        let snap3 = try await backend.subscribeOrCatchUp(SyncV2SubscribeRequest(tenantId: tenant, scopeKey: victimScope, clientSeq: 0))
        guard case .snapshotBootstrap(let s3) = snap3,
              let victimInstr = s3.chunks.flatMap({ $0 }).first(where: { if case .insertObject(1, victimId, _, _, _) = $0 { return true }; return false }),
              case .insertObject(1, victimId, _, _, let vCols) = victimInstr else {
            return XCTFail("Expected victim row intact")
        }
        let vMap = Dictionary(uniqueKeysWithValues: vCols.map { ($0.colId, $0.value) })
        XCTAssertEqual(vMap[2], .string("Updated Title"))
        XCTAssertEqual(vMap[3], .int64(777), "Omitted col 3 in InsertObject must NOT stomp existing live column with NULL")

        // Finding #4: Client-uploaded ScopeEnter & ScopeExit rejected with NACK(.policy)
        let rawScopeExit = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 12, scopeKey: victimScope, txHLC: h20, originActor: 1,
            instructions: [.scopeExit(tableId: 1, globalId: victimId, toScope: attackerScope, exitHLC: h20, actorHash: 1)]
        ))
        guard case .nack(12, .policy, _) = rawScopeExit else {
            return XCTFail("Expected NACK(.policy) for client-uploaded ScopeExit, got \(rawScopeExit)")
        }
        let rawScopeEnter = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 13, scopeKey: attackerScope, txHLC: h20, originActor: 1,
            instructions: [.scopeEnter(tableId: 1, globalId: UUID(), fromScope: victimScope, enterHLC: h20, actorHash: 1, columns: [], subInstructions: [])]
        ))
        guard case .nack(13, .policy, _) = rawScopeEnter else {
            return XCTFail("Expected NACK(.policy) for client-uploaded ScopeEnter, got \(rawScopeEnter)")
        }

        // Finding #5: LinkListInsert(h10) -> Move(h20, ord="Z") -> Erase(h15) -> Resurrect Insert(h18, ord="M")
        // MUST adopt ord="M" and _hlc=h18 (never resurrecting stale pre-delete ord="Z"!)
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 14, scopeKey: victimScope, txHLC: h20, originActor: 1,
            instructions: [.linkListMove(linkTableId: 11, globalId: linkId, lhs: victimId, newOrd: "Z", hlc: h20, actorHash: 1)]
        ))
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 15, scopeKey: victimScope, txHLC: h15, originActor: 1,
            instructions: [.linkListErase(linkTableId: 11, globalId: linkId, lhs: victimId, deletedHLC: h15, actorHash: 1)]
        ))
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 16, scopeKey: victimScope, txHLC: h18, originActor: 1,
            instructions: [.linkListInsert(linkTableId: 11, globalId: linkId, lhs: victimId, rhs: msgId, rhsTypeId: 2, ord: "M", hlc: h18, actorHash: 1)]
        ))
        let snap5 = try await backend.subscribeOrCatchUp(SyncV2SubscribeRequest(tenantId: tenant, scopeKey: victimScope, clientSeq: 0))
        guard case .snapshotBootstrap(let s5) = snap5,
              let linkInstr = s5.chunks.flatMap({ $0 }).first(where: { if case .linkListInsert(11, linkId, _, _, _, _, _, _) = $0 { return true }; return false }),
              case .linkListInsert(11, linkId, victimId, msgId, _, let resOrd, let resHLC, _) = linkInstr else {
            return XCTFail("Expected resurrected linkListInsert")
        }
        XCTAssertEqual(resOrd, "M", "Resurrected LinkList row must adopt new ord 'M', not stale pre-delete 'Z'")
        XCTAssertEqual(resHLC, h18)

        // #51 Backend regressions: empty scopeKey, empty/non-string colId==0, and duplicate colId==0 max-HLC consistency
        let emptyUploadScope = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 17, scopeKey: "", txHLC: h20, originActor: 1,
            instructions: [
                .insertObject(tableId: 1, globalId: UUID(), hlc: h20, actorHash: 1, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("x"), colHLC: h20, actorHash: 1)
                ])
            ]
        ))
        guard case .nack(17, .policy, _) = emptyUploadScope else {
            return XCTFail("Expected NACK(.policy) for empty request.scopeKey, got \(emptyUploadScope)")
        }

        let emptyCol0Insert = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 18, scopeKey: attackerScope, txHLC: h20, originActor: 2,
            instructions: [
                .insertObject(tableId: 1, globalId: UUID(), hlc: h20, actorHash: 2, columns: [
                    WireV2ColumnUpdate(colId: 0, value: .string(""), colHLC: h20, actorHash: 2)
                ])
            ]
        ))
        guard case .nack(18, .policy, _) = emptyCol0Insert else {
            return XCTFail("Expected NACK(.policy) for empty colId==0 on InsertObject, got \(emptyCol0Insert)")
        }

        let emptyCol0Update = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 19, scopeKey: victimScope, txHLC: h20, originActor: 1,
            instructions: [
                .updateColumns(tableId: 1, globalId: victimId, columns: [
                    WireV2ColumnUpdate(colId: 0, value: .string(""), colHLC: h20, actorHash: 1)
                ])
            ]
        ))
        guard case .nack(19, .policy, _) = emptyCol0Update else {
            return XCTFail("Expected NACK(.policy) for empty colId==0 on UpdateColumns, got \(emptyCol0Update)")
        }

        let nonStringCol0 = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 20, scopeKey: victimScope, txHLC: h20, originActor: 1,
            instructions: [
                .updateColumns(tableId: 1, globalId: victimId, columns: [
                    WireV2ColumnUpdate(colId: 0, value: .int64(42), colHLC: h20, actorHash: 1)
                ])
            ]
        ))
        guard case .nack(20, .schema, _) = nonStringCol0 else {
            return XCTFail("Expected NACK(.schema) for non-string colId==0, got \(nonStringCol0)")
        }

        // Duplicate colId==0 on brand-new InsertObject MUST resolve by max HLCStamp (matching applyInsertObject),
        // so [colId 0 = attackerScope @ h10, colId 0 = victimScope @ h20] is rejected by Phase A!
        let dupCol0NewInsert = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 21, scopeKey: attackerScope, txHLC: h20, originActor: 2,
            instructions: [
                .insertObject(tableId: 1, globalId: UUID(), hlc: h20, actorHash: 2, columns: [
                    WireV2ColumnUpdate(colId: 0, value: .string(attackerScope), colHLC: h10, actorHash: 2),
                    WireV2ColumnUpdate(colId: 0, value: .string(victimScope), colHLC: h20, actorHash: 2),
                    WireV2ColumnUpdate(colId: 1, value: .string("smuggled"), colHLC: h20, actorHash: 2),
                ])
            ]
        ))
        guard case .nack(21, .policy, _) = dupCol0NewInsert else {
            return XCTFail("Expected NACK(.policy) rejecting duplicate colId==0 max-HLC scope mismatch on new InsertObject, got \(dupCol0NewInsert)")
        }
    }
}
