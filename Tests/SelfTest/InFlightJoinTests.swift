import Foundation
import VeloxCore

/// `InFlightJoin`: the first caller per key starts, later ones join, `finish` hands back all.
@MainActor func runInFlightJoinTests() {
    section("InFlightJoin")
    let join = InFlightJoin<String>()
    let ran = Locked(0)
    equal(join.join("a") { ran.withLock { $0 += 1 } }, true, "first caller starts")
    equal(join.join("a") { ran.withLock { $0 += 10 } }, false, "second caller joins")
    equal(join.join("b") {}, true, "another key starts on its own")
    let waiters = join.finish("a")
    equal(waiters.count, 2, "finish returns every waiter")
    for w in waiters { w() }
    equal(ran.value, 11, "each waiter runs once")
    equal(join.finish("a").count, 0, "finished key is empty")
    equal(join.join("a") {}, true, "key starts again after finish")
}
