// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Observation

/// Tells Android the parts of the screen it does not show, and says what Android was told, so that the
/// layout lets the guest take more than the safe area only then. The rules are `EdgesLink`'s: this runs the
/// one exchange it hands out over the guest's adb shell, and hands it what the scene needs.
///
/// - The triggers are Android finishing its boot, a return to the foreground, and a settled change of what
///   the scene needs (`AppModel.edgesNeed`) or of the window's size: the scene's inputs are read again after
///   `settleDelay` without a further change, since a fold or a turn changes the window first and the rest
///   after.
/// - A start (a launch, a restart in the process, the end of a run) cancels the exchange that runs; what it
///   brings back later carries the old boot and is ignored.
/// - A release whose image carries no helper (`SystemInfo.displayEdges`) is asked nothing.
@MainActor
final class EdgesRuntime {
    /// One command in the guest's shell, with its limit.
    typealias Shell = @MainActor (_ command: String, _ limit: Duration) async throws -> ShellResult

    private weak var model: AppModel?
    private let shell: Shell
    private let makeID: () -> String
    private(set) var link = EdgesLink()
    /// A guest of this run exists, so the scene's changes are the layout's to state.
    private var running = false
    private var exchange: Task<Void, Never>?
    private var settling: Task<Void, Never>?
    private var observing = false
    /// How many changes of the scene's need were seen: a wait for quiet is over only if none came during it.
    private var changes = 0
    /// The runtime is writing the model's last settled need, which is no change of the scene.
    private var applying = false
    /// What the link was last told in this boot: the need and the window it was for. Only what an up link took in
    /// counts, never what was merely observed, so a settle back to a shape seen before Android was up is not a
    /// duplicate.
    private var lastTold: (need: EdgesPayload, window: CGSize?)?
    /// How long the scene's inputs stay unchanged before they are read.
    var settleDelay = GuestEdges.settleDelay
    /// A test replaces the wait.
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// The runtime's log line, without its prefix.
    var log: @MainActor (String) -> Void = { print("Andarium: \($0)") }

    init(model: AppModel, makeID: @escaping () -> String = EdgesRequest.randomID, shell: @escaping Shell) {
        self.model = model
        self.makeID = makeID
        self.shell = shell
    }

    // MARK: Events

    /// A guest starts, or restarts inside the process: nothing of an earlier boot stands, and the scene is
    /// read at once.
    func begin() {
        exchange?.cancel()
        link.guestStarted()
        lastTold = nil
        running = true
        model?.lastSettledNeed = nil
        publish()
        settleNow()
        observe()
    }

    /// Android finished booting: state what the scene needs.
    func androidIsUp() {
        guard running, let model, model.displayEdges >= 1 else { return }
        let need = model.edgesNeed?.payload
        let wasUp = link.up
        let ticket = link.androidIsUp(need, makeID: makeID)
        if !wasUp { noteTold(need) }
        run(ticket)
    }

    /// The application is in the foreground again: state it once more.
    func foreground() {
        guard running, let model, model.displayEdges >= 1 else { return }
        let ticket = link.trigger(model.edgesNeed?.payload, makeID: makeID)
        // A return that sent nothing (no need while the readings disagree, or a check already running) still owes
        // its recheck: nothing counts as told until a request goes out, so the settle that follows states the shape
        // even when it is the shape told before.
        if ticket == nil { lastTold = nil }
        run(ticket)
    }

    /// The run ended: nothing of it stands.
    func end() {
        running = false
        settling?.cancel()
        settling = nil
        exchange?.cancel()
        link.guestStarted()
        lastTold = nil
        model?.lastSettledNeed = nil
        publish()
    }

    // MARK: The scene's changes

    private func observe() {
        guard running, !observing, let model, model.displayEdges >= 1 else { return }
        observing = true
        withObservationTracking {
            _ = model.edgesNeed
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.observing = false
                if !self.applying { self.sceneChanged() }
            }
        }
    }

    /// Something the layout reads changed: wait for it to stop changing, then read it once. Every change starts the
    /// wait again, so a change and its undo are no quiet: the watch stays armed through the wait.
    private func sceneChanged() {
        guard running else { return }
        changes += 1
        observe()
        guard settling == nil else { return }
        settling = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let seen = changes
                await sleep(settleDelay)
                if Task.isCancelled { return }
                if changes == seen { break }
            }
            guard let self, !Task.isCancelled else { return }
            settling = nil
            settleNow()
            observe()
        }
    }

    /// Reads what the scene needs now and states it when it, or the window's size, is not what the link was last
    /// told. While the readings disagree there is no need, and the settle that follows is the trigger.
    func settleNow() {
        guard running, let model, model.displayEdges >= 1 else { return }
        let need = model.edgesNeed
        // A radius that moved by a point keeps its last value (`GuestEdges.need`).
        if let need, model.lastSettledNeed != need {
            applying = true
            model.lastSettledNeed = need
            applying = false
        }
        let window = model.screen?.window.size
        guard let payload = need?.payload else {
            run(link.trigger(nil, makeID: makeID))
            return
        }
        if let lastTold, lastTold.need == payload, lastTold.window == window { return }
        let ticket = link.trigger(payload, makeID: makeID)
        if link.up { noteTold(payload) }
        run(ticket)
    }

    /// The link took `need` in, as an exchange or as the follow-up it now owes.
    private func noteTold(_ need: EdgesPayload?) {
        guard let need else { return }
        lastTold = (need, model?.screen?.window.size)
    }

    // MARK: The exchange

    /// Runs the exchange the link handed out: one adb shell, whose answer is the link's to judge.
    private func run(_ ticket: EdgesLink.Ticket?) {
        publish()
        guard let ticket else { return }
        noteTold(ticket.request.payload)
        let command = EdgesShell.command(for: ticket.request)
        exchange = Task { @MainActor [weak self] in
            // A start or the end of the run that came before this task began cancelled it: nothing reaches the
            // shell for a boot that is over.
            guard let self, !Task.isCancelled else { return }
            let reply: EdgesLink.Reply
            do {
                let result = try await shell(command, EdgesShell.shellLimit)
                reply = .shell(status: result.exitCode, stdout: result.stdout)
            } catch {
                reply = .unreachable
            }
            // A start since sent it makes the reply another boot's, which the link ignores.
            let done = link.finished(ticket, reply, need: model?.edgesNeed?.payload, makeID: makeID)
            if let failure = done.failure { log("EDGES: \(failure.logText)") }
            run(done.next)
        }
    }

    /// Hands what the link stands for to the model.
    private func publish() {
        if let model, model.edgesLink != link { model.edgesLink = link }
    }
}
