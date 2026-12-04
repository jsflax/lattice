import Foundation
import Testing
@testable import Lattice

// Regression coverage for multi-attribute scanning in LatticeMacros.swift:
// `@Unique` must compose reliably with `@Indexed`, `@NoHistory`, `@FullText`,
// and `@Property(name:)` regardless of attribute ordering.

@Model final class MultiAttrIndexedThenUnique {
    @Indexed
    @Unique
    var email: String = ""

    @NoHistory
    @Indexed
    @Unique(allowsUpsert: true)
    var externalId: String = ""

    var displayName: String = ""

    init(email: String = "", externalId: String = "", displayName: String = "") {
        self.email = email
        self.externalId = externalId
        self.displayName = displayName
    }
}

@Model final class MultiAttrUniqueThenOthers {
    @Unique
    @Indexed
    @NoHistory
    var code: String = ""

    @FullText
    @Unique
    var headline: String = ""

    init(code: String = "", headline: String = "") {
        self.code = code
        self.headline = headline
    }
}

@Model final class MultiAttrCompoundAndMapped {
    @Property(name: "tenant_col")
    var tenant: String = ""

    @Indexed
    @NoHistory
    @Unique(compoundedWith: \Self.tenant, allowsUpsert: true)
    var slug: String = ""

    @Property(name: "custom_key")
    @Unique
    var key: String = ""

    @Unique
    @Property(name: "other_key")
    var other: String = ""

    init(tenant: String = "", slug: String = "", key: String = "", other: String = "") {
        self.tenant = tenant
        self.slug = slug
        self.key = key
        self.other = other
    }
}

@Suite("LatticeMacros Multi-Attribute @Unique Tests")
final class MultiAttributeMacroTests: BaseTest {

    @Test func indexedAndNoHistoryBeforeUniquePreservesAllAttributes() {
        #expect(MultiAttrIndexedThenUnique.indexedProperties == ["email", "externalId"])
        #expect(MultiAttrIndexedThenUnique.noHistoryProperties == ["externalId"])
        #expect(MultiAttrIndexedThenUnique.constraints.count == 2)

        let emailConstraint = MultiAttrIndexedThenUnique.constraints.first { $0.columns == ["email"] }
        #expect(emailConstraint != nil)
        #expect(emailConstraint?.allowsUpsert == false)

        let externalConstraint = MultiAttrIndexedThenUnique.constraints.first { $0.columns == ["externalId"] }
        #expect(externalConstraint != nil)
        #expect(externalConstraint?.allowsUpsert == true)
    }

    @Test func uniqueBeforeIndexedNoHistoryAndFullTextPreservesAllAttributes() {
        #expect(MultiAttrUniqueThenOthers.indexedProperties == ["code"])
        #expect(MultiAttrUniqueThenOthers.noHistoryProperties == ["code"])
        #expect(MultiAttrUniqueThenOthers.fullTextProperties == ["headline"])
        #expect(MultiAttrUniqueThenOthers.constraints.count == 2)
        #expect(MultiAttrUniqueThenOthers.constraints.contains { $0.columns == ["code"] && !$0.allowsUpsert })
        #expect(MultiAttrUniqueThenOthers.constraints.contains { $0.columns == ["headline"] && !$0.allowsUpsert })
    }

    @Test func compoundUniqueAndMappedPropertyNamesComposeInAnyOrder() {
        #expect(MultiAttrCompoundAndMapped.indexedProperties == ["slug"])
        #expect(MultiAttrCompoundAndMapped.noHistoryProperties == ["slug"])
        #expect(MultiAttrCompoundAndMapped.constraints.count == 3)
        #expect(MultiAttrCompoundAndMapped.constraints.contains {
            $0.columns == ["slug", "tenant_col"] && $0.allowsUpsert
        })
        #expect(MultiAttrCompoundAndMapped.constraints.contains {
            $0.columns == ["custom_key"] && !$0.allowsUpsert
        })
        #expect(MultiAttrCompoundAndMapped.constraints.contains {
            $0.columns == ["other_key"] && !$0.allowsUpsert
        })
    }

    @Test func multiAttributeUniqueConstraintsEnforcedAtRuntime() throws {
        let lattice = try testLattice(MultiAttrIndexedThenUnique.self)

        try lattice.add(MultiAttrIndexedThenUnique(email: "a@example.com", externalId: "ext-1", displayName: "Alice"))
        // Upsert on `externalId` (which appeared AFTER `@NoHistory @Indexed`) replaces the row in place.
        try lattice.add(MultiAttrIndexedThenUnique(email: "a@example.com", externalId: "ext-1", displayName: "Alice v2"))
        #expect(lattice.objects(MultiAttrIndexedThenUnique.self).count == 1)
        #expect(lattice.objects(MultiAttrIndexedThenUnique.self).first?.displayName == "Alice v2")

        // Non-upsert `@Unique` on `email` (which appeared AFTER `@Indexed`) must reject duplicates.
        #expect(throws: LatticeError.self) {
            try lattice.add(MultiAttrIndexedThenUnique(email: "a@example.com", externalId: "ext-2", displayName: "Bob"))
        }
    }
}
