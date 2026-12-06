import Foundation
import GRDB
import RakerModel

/// The user's exclusions and locked originals.
public struct UserRuleStore: Sendable {
    let writer: any DatabaseWriter

    /// Every rule, oldest first.
    public func all() throws -> [UserRule] {
        try writer.read { db in
            try UserRuleRow.order(Column("createdAt")).fetchAll(db).compactMap(\.rule)
        }
    }

    /// Adds a rule; a rule of the same kind for the same path is kept as it is.
    public func add(_ rule: UserRule) throws {
        try writer.write { db in
            try UserRuleRow(rule).insert(db, onConflict: .ignore)
        }
    }

    /// Ranks rules in the given order, the first highest, by giving them the dates that order the
    /// list (`UserRule.Kind.preferFolder`). Rules not listed keep their dates.
    public func rank(_ ids: [UUID]) throws {
        try writer.write { db in
            let rows = try UserRuleRow.fetchAll(db, keys: ids.map(\.uuidString))
            var dates = rows.map(\.createdAt).sorted()
            // Equal dates would leave the order to chance; space them a millisecond apart.
            for index in dates.indices.dropFirst() where dates[index] <= dates[index - 1] {
                dates[index] = dates[index - 1].addingTimeInterval(0.001)
            }
            let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
            for (date, id) in zip(dates, ids.filter { byID[$0] != nil }) {
                guard var row = byID[id] else { continue }
                row.createdAt = date
                try row.update(db)
            }
        }
    }

    public func remove(id: UUID) throws {
        try writer.write { db in
            _ = try UserRuleRow.deleteOne(db, key: id.uuidString)
        }
    }
}

private struct UserRuleRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "userRule"

    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }

    var id: UUID
    var path: String
    var kind: String
    var createdAt: Date

    init(_ rule: UserRule) {
        id = rule.id
        path = rule.path
        kind = rule.kind.rawValue
        createdAt = rule.createdAt
    }

    /// Nil for a kind this version doesn't know, so newer databases still open.
    var rule: UserRule? {
        UserRule.Kind(rawValue: kind).map { UserRule(id: id, path: path, kind: $0, createdAt: createdAt) }
    }
}
