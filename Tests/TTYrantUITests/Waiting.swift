import Foundation

/// A command for a shell, by the name of `sleep`, that runs until its pane is
/// closed. One that ends by itself can start and end between two looks of
/// `waitUntil`: on CI the tests have held the main thread for minutes, longer
/// than `sleep 60` runs, and the test then found a shell with nothing in it.
let sleepsForGood = "sleep 1000000"

/// Waits until something is true. Whether it is, in the end.
///
/// The UI tests start together and share the main thread and the threads tasks
/// run on. So it gives up only after many looks, as others can hold the main
/// thread past any deadline, and after a long time, as what is waited for can
/// need a thread that others have. Neither is reached unless something is wrong.
/// Where a look itself takes long, as at what is drawn, `pause` is for longer.
@MainActor
@discardableResult
func waitUntil(every pause: Duration = .milliseconds(5), _ isTrue: () throws -> Bool) async rethrows -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(60)
    var looks = 0
    while try !isTrue() {
        // Its test's own time limit is up.
        if Task.isCancelled { return false }
        if looks >= 100, clock.now >= deadline { return false }
        looks += 1
        try? await clock.sleep(for: pause)
    }
    return true
}

/// Whether the main queue goes on inside what calls this, as it is to while a dialog is open. It does not inside a task
/// or a block of that queue.
///
/// Another test may run the loop from its own task, and what it calls is then inside that one: try again when false.
@MainActor
func mainQueueGoesOn() -> Bool {
    final class Ran { var it = false }
    let ran = Ran()
    DispatchQueue.main.async { MainActor.assumeIsolated { ran.it = true } }
    let end = Date(timeIntervalSinceNow: 0.25)
    while !ran.it, Date() < end { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
    return ran.it
}
