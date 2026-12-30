import Foundation

extension Workspace {
    /// The listener only signals changes to a bounded queue. One main-actor
    /// admission gate covers model operations, local chat and both HTTP APIs.
    func processAPIQueue() {
        guard api.running || api.sharingWithFritz else { return }
        api.refreshQueue()
        guard !busy, !resizingContext, modelChange == nil, let resident = status, resident.phase == .loaded,
              let ticket = api.reserve() else { return }
        guard beginInference(resident.id, operation: "Local API") == nil else {
            api.finish(ticket)
            return
        }
        status?.phase = .running
        task = Task {
            defer {
                api.finish(ticket)
                endOperation()
            }
            do {
                try await runtime.run(ModelRequest(operation: .serve, ticket: ticket)) { event in
                    guard event.type == .complete else { throw ChatFailure("Unexpected Local API event.") }
                    status?.lastUsage = event.usage
                    status?.lastTiming = event.timing
                }
                finishInference()
            } catch {
                // A cancelled Swift stream may return while native cancellation
                // is still unwinding. Keep this ticket until the worker joins.
                if Task.isCancelled { await runtime.waitUntilIdle() }
                finishInference(error)
            }
        }
    }

    func stopAPIRequest(_ ticket: UInt64) {
        guard api.activeTicket == ticket else { return }
        api.interrupt()
        task?.cancel()
    }

    struct ModelChange {
        let target: String
        let generation: UInt64
        let send: Bool
    }

    func approveChange(to id: String, replacing generation: UInt64?, send: Bool) -> Bool {
        guard api.running, let current = api.generation, status?.id != id,
              current != generation else { return true }
        modelChange = ModelChange(target: id, generation: current, send: send)
        return false
    }

    func resolveChange(_ change: ModelChange?) {
        modelChange = nil
        defer { processAPIQueue() }
        guard let change, api.generation == change.generation else { return }
        if change.send {
            if history.chat.model == change.target { send(replacing: change.generation) }
        } else {
            toggle(change.target, replacing: change.generation)
        }
    }
}
