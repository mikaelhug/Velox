extension Array where Element == Double {
    /// Append, then drop the oldest so at most `cap` remain — a sparkline's rolling history.
    mutating func appendCapped(_ value: Double, cap: Int) {
        append(value)
        if count > cap { removeFirst(count - cap) }
    }
}
