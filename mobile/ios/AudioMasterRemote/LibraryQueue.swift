import Foundation

/// Queue operations deliberately keep the current track and playback history
/// separate from the editable upcoming list.
enum LibraryQueueOrder {
    static func upcoming<T: Identifiable>(_ queue: [T], current: T.ID?) -> [T] {
        guard let current, let index = queue.firstIndex(where: { $0.id == current }) else { return [] }
        return Array(queue.dropFirst(index + 1))
    }

    static func replacingUpcoming<T: Identifiable>(_ queue: [T], current: T.ID?, with upcoming: [T]) -> [T] {
        guard let current, let index = queue.firstIndex(where: { $0.id == current }) else { return queue }
        return Array(queue.prefix(index + 1)) + upcoming
    }

    static func moving<T>(_ values: [T], from offsets: IndexSet, to destination: Int) -> [T] {
        guard destination >= 0, destination <= values.count,
              offsets.allSatisfy({ values.indices.contains($0) }) else { return values }
        let selected = offsets.map { values[$0] }
        var remaining = values.enumerated().filter { !offsets.contains($0.offset) }.map { $0.element }
        let insertion = destination - offsets.filter { $0 < destination }.count
        remaining.insert(contentsOf: selected, at: insertion)
        return remaining
    }

    static func removing<T>(_ values: [T], at offsets: IndexSet) -> [T] {
        values.enumerated().filter { !offsets.contains($0.offset) }.map { $0.element }
    }

    static func adjacent<T: Identifiable>(_ queue: [T], current: T.ID?, direction: Int, available: (T) -> Bool) -> T? {
        guard let current, let index = queue.firstIndex(where: { $0.id == current }), direction != 0 else { return nil }
        if direction > 0 { return queue.dropFirst(index + 1).first(where: available) }
        return queue.prefix(index).reversed().first(where: available)
    }
}
