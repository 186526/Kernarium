// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import AndariumCore
import AndariumCoreTestSupport

/// The position source and the guest's receiver as a test plays them: every
/// call is kept, in order.
@MainActor
private final class Recorder: LocationUpdates, LocationSink {
    enum Event: Equatable {
        case start, stop, clear
        case report(LocationFix)
    }

    private(set) var events: [Event] = []
    /// The position the system last read, as `lastKnown` answers it.
    var known: LocationFix?

    func lastKnown() -> LocationFix? { known }
    func start() { events.append(.start) }
    func stop() { events.append(.stop) }
    func report(_ fix: LocationFix) { events.append(.report(fix)) }
    func clear() { events.append(.clear) }

    var starts: Int { events.filter { $0 == .start }.count }
    var stops: Int { events.filter { $0 == .stop }.count }
    var clears: Int { events.filter { $0 == .clear }.count }
    var reports: [LocationFix] {
        events.compactMap { if case .report(let fix) = $0 { fix } else { nil } }
    }

    func forget() { events.removeAll() }
}

private func fix(approximate: Bool = false, at seconds: Double = 1_800_000_000) -> LocationFix {
    LocationFix(
        utcNanoseconds: Int64(seconds * 1e9), latitude: 37.3349, longitude: -122.009, approximate: approximate,
        horizontalAccuracy: approximate ? 5000 : 8)
}

/// The conditions that put the guest's receiver on a real position, and the
/// order in which the held position goes.
@MainActor
struct LocationSessionTests {
    /// The two clocks the session judges positions by, as a test moves them:
    /// time passing moves both, and setting the wall clock moves it alone. The
    /// positions' times (`fix(at:)`) are seconds on the wall clock.
    private final class Clocks {
        var wall: Int64 = 1_800_001_000 * 1_000_000_000
        var monotonic: Int64 = 5_000_000_000_000
        var wallSeconds: Double { Double(wall) / 1e9 }

        func pass(_ seconds: Double) {
            wall += Int64(seconds * 1e9)
            monotonic += Int64(seconds * 1e9)
        }

        /// The wall clock is set `seconds` ahead (negative: back).
        func set(_ seconds: Double) { wall += Int64(seconds * 1e9) }
    }

    private let clocks = Clocks()

    private func rig() -> (LocationSession, Recorder) {
        let recorder = Recorder()
        let clocks = clocks
        let session = LocationSession(
            updates: recorder, sink: recorder,
            clocks: LocationClocks(wall: { clocks.wall }, monotonic: { clocks.monotonic }))
        return (session, recorder)
    }

    /// A session with everything but the receiver's power true.
    private func ready(_ authorization: LocationAuthorization = .precise) -> (LocationSession, Recorder) {
        let (session, recorder) = rig()
        session.update(enabled: true, authorization: authorization, foreground: true, running: true)
        return (session, recorder)
    }

    // MARK: When positions are read

    @Test func nothingIsReadUntilTheGuestPowersItsReceiver() {
        let (session, recorder) = ready()
        #expect(!session.isLocating)
        #expect(recorder.starts == 0)
        session.receiverPower(true)
        #expect(session.isLocating)
        #expect(recorder.starts == 1)
    }

    @Test func positionsAreReadOnlyWhenEveryConditionHolds() {
        let flags = [true, false]
        for enabled in flags {
            for allowed in flags {
                for foreground in flags {
                    for running in flags {
                        for powered in flags {
                            let (session, recorder) = rig()
                            session.update(
                                enabled: enabled, authorization: allowed ? .precise : .denied,
                                foreground: foreground, running: running)
                            session.receiverPower(powered)
                            let expected = enabled && allowed && foreground && running && powered
                            let state = "enabled \(enabled) allowed \(allowed) foreground \(foreground) running \(running) powered \(powered)"
                            #expect(session.isLocating == expected, Comment(rawValue: state))
                            #expect(recorder.starts == (expected ? 1 : 0), Comment(rawValue: state))
                        }
                    }
                }
            }
        }
    }

    @Test(arguments: [
        LocationAuthorization.notDetermined, .servicesOff, .restricted, .denied,
    ])
    func noAuthorizationMeansNoReading(_ authorization: LocationAuthorization) {
        let (session, recorder) = ready(authorization)
        session.receiverPower(true)
        #expect(!session.isLocating)
        #expect(recorder.events.isEmpty || recorder.starts == 0)
        session.deliver(fix())
        #expect(recorder.reports.isEmpty)
    }

    @Test func approximateAccessReadsToo() {
        let (session, recorder) = ready(.approximate)
        session.receiverPower(true)
        #expect(session.isLocating)
        session.deliver(fix(approximate: true))
        #expect(recorder.reports == [fix(approximate: true)])
    }

    /// The ways a reading ends.
    enum Ending: CaseIterable, Sendable {
        case switchOff, accessRefused, background, runEnded, receiverOff, guestRestart

        @MainActor func apply(to session: LocationSession) {
            switch self {
            case .switchOff:
                session.update(enabled: false, authorization: .precise, foreground: true, running: true)
            case .accessRefused:
                session.update(enabled: true, authorization: .denied, foreground: true, running: true)
            case .background:
                session.update(enabled: true, authorization: .precise, foreground: false, running: true)
            case .runEnded:
                session.update(enabled: true, authorization: .precise, foreground: true, running: false)
            case .receiverOff:
                session.receiverPower(false)
            case .guestRestart:
                session.guestRestarted()
            }
        }
    }

    @Test(arguments: Ending.allCases)
    func eachConditionEndingStopsTheReadingAndDropsTheHeldPosition(_ ending: Ending) {
        let (session, recorder) = ready()
        session.receiverPower(true)
        session.deliver(fix())
        recorder.forget()
        ending.apply(to: session)
        #expect(!session.isLocating)
        #expect(recorder.events.contains(.stop))
        #expect(recorder.events.contains(.clear))
        // What arrives after the stop is not the guest's.
        recorder.forget()
        session.deliver(fix(at: 1_800_000_001))
        #expect(recorder.events.isEmpty)
    }

    @Test func theSwitchAppliesAtOnceInBothDirections() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        session.deliver(fix())
        recorder.forget()
        session.update(enabled: false, authorization: .precise, foreground: true, running: true)
        #expect(recorder.events == [.stop, .clear])
        recorder.forget()
        session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        // The guest's receiver is still powered, so the reading begins again.
        #expect(session.isLocating)
        #expect(recorder.events == [.start])
    }

    // MARK: The receiver's power is a level

    @Test func repeatedPowerEventsChangeNothing() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        session.receiverPower(true)
        #expect(recorder.starts == 1)
        session.receiverPower(false)
        session.receiverPower(false)
        #expect(recorder.stops == 1)
    }

    @Test func aLateEventAfterTheRunEndsStartsNothing() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        session.update(enabled: true, authorization: .precise, foreground: true, running: false)
        recorder.forget()
        // The runtime's event for the guest that just ended arrives late.
        session.receiverPower(true)
        #expect(!session.isLocating)
        #expect(recorder.events.isEmpty)
        // The next run does not inherit it.
        session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        #expect(!session.isLocating)
        #expect(recorder.starts == 0)
    }

    @Test func aRestartForgetsThePowerUntilTheNewBootPowersItAgain() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        session.guestRestarted()
        #expect(!session.isLocating)
        // The restart's own "off" event is a repeat of what is forgotten.
        session.receiverPower(false)
        #expect(recorder.stops == 1)
        session.receiverPower(true)
        #expect(session.isLocating)
        #expect(recorder.starts == 2)
    }

    @Test func theForegroundComingBackReadsAgainWhileThePowerHolds() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        session.update(enabled: true, authorization: .precise, foreground: false, running: true)
        #expect(!session.isLocating)
        session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        #expect(session.isLocating)
        #expect(recorder.starts == 2 && recorder.stops == 1)
    }

    // MARK: A device that stands still

    @Test func theLastKnownPositionReachesTheReceiverWhenReadingStarts() {
        let (session, recorder) = ready()
        recorder.forget()
        recorder.known = fix(at: 1_799_999_000)
        session.receiverPower(true)
        // Whatever its age: the receiver decides whether it is still worth
        // reporting.
        #expect(recorder.events == [.start, .report(fix(at: 1_799_999_000))])
        #expect(session.failure == nil)
    }

    @Test func noLastKnownPositionSeedsNothing() {
        let (session, recorder) = ready()
        recorder.forget()
        session.receiverPower(true)
        #expect(recorder.events == [.start])
    }

    @Test func aLiveSessionNeverWithdrawsAPositionByItself() {
        let (session, recorder) = ready()
        recorder.forget()
        session.receiverPower(true)
        session.deliver(fix())
        // The system has nothing new, however long: that is no failure.
        #expect(recorder.events == [.start, .report(fix())])
        #expect(session.isLocating && session.failure == nil)
    }

    @Test func theLastKnownPositionOfTheOtherClassIsNotSeeded() {
        let (precise, preciseRecorder) = ready(.precise)
        preciseRecorder.known = fix(approximate: true)
        precise.receiverPower(true)
        #expect(preciseRecorder.reports.isEmpty)

        let (approximate, approximateRecorder) = ready(.approximate)
        approximateRecorder.known = fix(approximate: false)
        approximate.receiverPower(true)
        #expect(approximateRecorder.reports.isEmpty)
    }

    @Test func anApproximateSeedFinerThanAReducedPositionCanBeIsNotSeeded() {
        let area = LocationSession.reducedAccuracyFloor
        for (accuracy, seeded) in [(area - 1, false), (area, true), (5000.0, true)] {
            let (session, recorder) = ready(.approximate)
            recorder.known = LocationFix(
                utcNanoseconds: 1_800_000_000_000_000_000, latitude: 37.3349, longitude: -122.009, approximate: true,
                horizontalAccuracy: accuracy)
            session.receiverPower(true)
            #expect(recorder.reports.count == (seeded ? 1 : 0), Comment(rawValue: "accuracy \(accuracy)"))
        }
        // A reduced fix with no accuracy at all cannot show it is reduced.
        let (session, recorder) = ready(.approximate)
        recorder.known = LocationFix(
            utcNanoseconds: 1_800_000_000_000_000_000, latitude: 37.3349, longitude: -122.009, approximate: true)
        session.receiverPower(true)
        #expect(recorder.reports.isEmpty)
    }

    @Test func eachNewReadingSeedsAgain() {
        let (session, recorder) = ready()
        recorder.known = fix()
        session.receiverPower(true)
        session.receiverPower(false)
        session.receiverPower(true)
        #expect(recorder.reports == [fix(), fix()])
        #expect(recorder.starts == 2)
    }

    // MARK: When iOS cannot read a position

    @Test func aDeviceThatCannotBePlacedKeepsTheHeldPositionAndShowsTheFailure() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        session.deliver(fix())
        recorder.forget()
        // iOS says this when it has nothing new, as a device that stands still
        // does: the receiver keeps what it holds, and the reading goes on.
        session.failed(.unavailable)
        #expect(recorder.events.isEmpty)
        #expect(session.failure == .unavailable)
        #expect(session.isLocating)
        // The same failure again changes nothing.
        session.failed(.unavailable)
        #expect(recorder.events.isEmpty)
        // The next position is the receiver's and ends the failure.
        session.deliver(fix(at: 1_800_000_005))
        #expect(recorder.events == [.report(fix(at: 1_800_000_005))])
        #expect(session.failure == nil)
        // A failure after that is a new one, and drops nothing either.
        session.failed(.unavailable)
        #expect(session.failure == .unavailable && recorder.clears == 0)
    }

    @Test func aRefusalAfterAnUnplacedDeviceStillDropsThePosition() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        session.deliver(fix())
        session.failed(.unavailable)
        recorder.forget()
        session.failed(.denied)
        #expect(recorder.events == [.clear, .stop])
        #expect(session.failure == .denied && !session.isLocating)
    }

    @Test func aRefusalEndsTheReadingAndDropsThePositionOnce() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        session.deliver(fix())
        recorder.forget()
        session.failed(.denied)
        #expect(recorder.events == [.clear, .stop])
        #expect(session.failure == .denied)
        #expect(!session.isLocating)
        // What arrives after it is not the guest's.
        session.deliver(fix(at: 1_800_000_006))
        #expect(recorder.reports.isEmpty)
        // The access arriving with the same state starts nothing again.
        session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        session.receiverPower(true)
        #expect(!session.isLocating && recorder.starts == 0)
    }

    @Test func readingStartsAgainWhenTheAccessChangesAfterARefusal() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        session.failed(.denied)
        // iOS says so through its own callback, and the person allows it again.
        session.update(enabled: true, authorization: .denied, foreground: true, running: true)
        recorder.forget()
        session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        #expect(session.isLocating && session.failure == nil)
        // The change of access drops what the receiver holds, as it always does.
        #expect(recorder.events == [.clear, .start])
        // A reading measured since the access changed is the guest's.
        clocks.pass(1)
        let fresh = measured(0.5)
        session.deliver(fresh)
        #expect(recorder.reports == [fresh])
    }

    @Test func aFailureOutsideAReadingMeansNothing() {
        let (session, recorder) = ready()
        recorder.forget()
        session.failed(.unavailable)
        session.failed(.denied)
        #expect(session.failure == nil && recorder.events.isEmpty)
        // Nor after the reading ended: a late error of the old reading.
        session.receiverPower(true)
        session.receiverPower(false)
        recorder.forget()
        session.failed(.unavailable)
        #expect(session.failure == nil && recorder.events.isEmpty)
    }

    @Test func aFailureEndsWithTheReading() {
        let (session, _) = ready()
        session.receiverPower(true)
        session.failed(.unavailable)
        session.receiverPower(false)
        #expect(session.failure == nil)
        session.receiverPower(true)
        #expect(session.failure == nil)
    }

    // MARK: What was withdrawn stays withdrawn

    /// The position the system holds, measured `ago` seconds before now.
    private func measured(_ ago: Double, approximate: Bool = false) -> LocationFix {
        fix(approximate: approximate, at: clocks.wallSeconds - ago)
    }

    /// The system may still hold a position the person's claim on has ended
    /// with, and offers it again when reading restarts: it is the guest's only
    /// if it was measured after the withdrawal.
    private func withdrawn(_ withdraw: (LocationSession) -> Void, again: (LocationSession) -> Void) {
        let (session, recorder) = ready()
        let before = measured(100)
        recorder.known = before
        session.receiverPower(true)
        #expect(recorder.reports == [before])
        recorder.forget()

        clocks.pass(100)
        withdraw(session)
        again(session)
        let withdrawnAt = clocks.wallSeconds
        clocks.pass(10)
        // The cache still holds what was measured before: it is not offered.
        session.receiverPower(true)
        #expect(session.isLocating)
        #expect(recorder.reports.isEmpty)
        // A queued reading from before is not either, nor one at the instant.
        session.deliver(before)
        session.deliver(fix(at: withdrawnAt - 5))
        session.deliver(fix(at: withdrawnAt))
        #expect(recorder.reports.isEmpty)
        // A reading measured since is.
        session.deliver(fix(at: withdrawnAt + 1))
        #expect(recorder.reports == [fix(at: withdrawnAt + 1)])
        // And so is a cache that now holds one.
        recorder.known = fix(at: withdrawnAt + 2)
        session.receiverPower(false)
        session.receiverPower(true)
        #expect(recorder.reports.last == fix(at: withdrawnAt + 2))
    }

    @Test func aRefusalEndsTheClaimOnWhatWasMeasuredBefore() {
        withdrawn(
            { session in
                session.failed(.denied)
                session.update(enabled: true, authorization: .denied, foreground: true, running: true)
            },
            again: { $0.update(enabled: true, authorization: .precise, foreground: true, running: true) })
    }

    @Test func loseTheAccessAndGetItBackAndWhatWasMeasuredBeforeStaysWithdrawn() {
        withdrawn(
            { session in session.update(enabled: true, authorization: .servicesOff, foreground: true, running: true) },
            again: { $0.update(enabled: true, authorization: .precise, foreground: true, running: true) })
    }

    @Test func turningTheSwitchOffAndOnEndsTheClaimOnWhatWasMeasuredBefore() {
        withdrawn(
            { session in session.update(enabled: false, authorization: .precise, foreground: true, running: true) },
            again: { $0.update(enabled: true, authorization: .precise, foreground: true, running: true) })
    }

    @Test func aRunEndingEndsTheClaimOnWhatTheNextRunMightSeed() {
        withdrawn(
            { session in session.update(enabled: true, authorization: .precise, foreground: true, running: false) },
            again: { $0.update(enabled: true, authorization: .precise, foreground: true, running: true) })
    }

    @Test func aChangeOfAccuracyEndsTheClaimOnWhatWasMeasuredBefore() {
        // The cache may hold a position of the grant that went.
        let (session, recorder) = ready(.precise)
        recorder.known = measured(100, approximate: true)
        session.update(enabled: true, authorization: .approximate, foreground: true, running: true)
        session.receiverPower(true)
        #expect(recorder.reports.isEmpty)
        // One measured since is the approximate position.
        clocks.pass(1)
        let area = fix(approximate: true, at: clocks.wallSeconds - 0.5)
        session.deliver(area)
        #expect(recorder.reports == [area])
    }

    @Test func leavingTheFrontOrAPowerCycleWithdrawsNothingOfThePersons() {
        let (session, recorder) = ready()
        let held = measured(100)
        recorder.known = held
        session.receiverPower(true)
        recorder.forget()
        // The same stationary position is still the guest's when Andarium
        // comes back, and when the guest's receiver starts again.
        clocks.pass(100)
        session.update(enabled: true, authorization: .precise, foreground: false, running: true)
        clocks.pass(100)
        session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        #expect(recorder.reports == [held])
        session.receiverPower(false)
        session.receiverPower(true)
        #expect(recorder.reports == [held, held])
    }

    @Test func aDeviceThatCannotBePlacedWithdrawsNothingOfThePersons() {
        let (session, recorder) = ready()
        let held = measured(100)
        recorder.known = held
        session.receiverPower(true)
        recorder.forget()
        clocks.pass(100)
        session.failed(.unavailable)
        session.receiverPower(false)
        session.receiverPower(true)
        #expect(recorder.reports == [held])
    }

    @Test func theFirstAnswerOfTheSystemIsNoWithdrawal() {
        // Nothing could have been read before there was an answer, so the
        // system's last position is the guest's when the first one arrives.
        let (session, recorder) = rig()
        let held = measured(3600)
        recorder.known = held
        session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        session.receiverPower(true)
        #expect(recorder.reports == [held])
    }

    // MARK: A wall clock that is set

    @Test func aSecondWithdrawalAfterTheWallClockWentBackDoesNotMoveTheFirstBack() {
        let (session, recorder) = ready()
        let held = measured(100)
        recorder.known = held
        session.receiverPower(true)
        recorder.forget()

        // The switch goes off and on: the held position is withdrawn.
        clocks.pass(100)
        session.update(enabled: false, authorization: .precise, foreground: true, running: true)
        clocks.pass(5)
        session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        #expect(recorder.reports.isEmpty)

        // The wall clock is set back an hour, and the person turns the switch
        // off and on again: the same position is still withdrawn.
        clocks.set(-3600)
        session.clockChanged()
        clocks.pass(5)
        session.update(enabled: false, authorization: .precise, foreground: true, running: true)
        clocks.pass(5)
        session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        session.receiverPower(false)
        session.receiverPower(true)
        #expect(recorder.reports.isEmpty)
    }

    @Test func aPositionOfTheOldClockThatTheWallClockPassedAgainIsNotSeededAfterADowngrade() {
        let (session, recorder) = ready(.precise)
        // A precise position is measured at 12:00 (here: now), and the guest
        // has it.
        let precise = measured(0)
        session.receiverPower(true)
        clocks.pass(0.5)
        session.deliver(precise)
        #expect(recorder.reports == [precise])
        recorder.forget()

        // The wall clock is set back a minute, and then the person reduces
        // Precise Location. The system's cache still holds the precise
        // position, and the wall clock has passed its time again.
        clocks.set(-62)
        clocks.pass(1)
        session.update(enabled: true, authorization: .approximate, foreground: true, running: true)
        clocks.pass(1)
        recorder.known = LocationFix(
            utcNanoseconds: precise.utcNanoseconds, latitude: precise.latitude, longitude: precise.longitude,
            approximate: true, horizontalAccuracy: 1200)
        session.receiverPower(false)
        session.receiverPower(true)
        #expect(recorder.reports.isEmpty)
    }

    /// The sequence of the review: a position is timed `after` seconds into a
    /// stretch of the wall clock; 61 seconds on the wall clock is set back 62
    /// seconds, so that the position's time is in the stretch the clock has
    /// now covered twice, and the person reduces Precise Location. The system's
    /// cache holds the position, tagged approximate.
    private func cacheAfterADowngradeInAStretchTheWallClockCoveredTwice(seen: Bool) -> Recorder {
        let (session, recorder) = ready(.precise)
        session.receiverPower(true)
        let origin = clocks.wallSeconds
        let precise = fix(at: origin + 0.7)
        if seen {
            session.deliver(precise)
            #expect(recorder.reports == [precise])
        }
        recorder.forget()
        clocks.pass(61)
        session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        clocks.set(-62)
        clocks.pass(1.5)
        session.update(enabled: true, authorization: .approximate, foreground: true, running: true)
        clocks.pass(1)
        recorder.known = LocationFix(
            utcNanoseconds: precise.utcNanoseconds, latitude: precise.latitude, longitude: precise.longitude,
            approximate: true, horizontalAccuracy: 1200)
        session.receiverPower(false)
        session.receiverPower(true)
        return recorder
    }

    @Test func aPositionTheSessionSawIsNotSeededAsApproximateWhenTheWallClockPassedItsTimeAgain() {
        #expect(cacheAfterADowngradeInAStretchTheWallClockCoveredTwice(seen: true).reports.isEmpty)
    }

    @Test func aPositionNeverSeenBeforeThatIsInAStretchOfTheWallClockThatPassedTwiceIsNotSeeded() {
        #expect(cacheAfterADowngradeInAStretchTheWallClockCoveredTwice(seen: false).reports.isEmpty)
    }

    @Test func aPositionDeliveredAgainAfterTheWallClockWentBackKeepsItsInstant() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        let origin = clocks.wallSeconds
        let held = fix(at: origin + 0.7)
        session.deliver(held)
        #expect(recorder.reports == [held])
        recorder.forget()
        clocks.pass(61)
        // The wall clock is set back 62 seconds: by it the position was
        // measured just now. It was measured 61 seconds ago.
        clocks.set(-62)
        clocks.pass(1.5)
        session.clockChanged()
        clocks.pass(1)
        session.deliver(held)
        #expect(recorder.reports.isEmpty)
    }

    @Test func readingsAfterTheWallClockWentBackAreTheGuestsAtOnceUnderReducedAccess() {
        let (session, recorder) = ready(.approximate)
        session.receiverPower(true)
        recorder.forget()
        clocks.pass(30)

        // The wall clock is set back a day. A reading queued from before is
        // ambiguous and dropped; one measured since is the guest's, whatever
        // the wall clock has yet to reach.
        let queued = fix(approximate: true, at: clocks.wallSeconds - 5)
        clocks.set(-86_400)
        session.clockChanged()
        clocks.pass(1)
        session.deliver(queued)
        #expect(recorder.reports.isEmpty)
        let fresh = fix(approximate: true, at: clocks.wallSeconds - 0.2)
        session.deliver(fresh)
        #expect(recorder.reports == [fresh])
    }

    @Test func aStepOfTheWallClockNobodyToldUsOfIsFoundByTheClocksDisagreeing() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        recorder.forget()
        clocks.pass(30)
        session.deliver(measured(1))
        #expect(recorder.reports.count == 1)
        recorder.forget()

        // No notification: the wall clock is simply 62 seconds behind at the
        // next event. A reading measured 100 seconds ago looks 39 seconds old
        // by it, as if measured since; the clocks disagree, so it is not
        // trusted, and the next reading, measured after it, is the guest's.
        let queued = measured(100)
        clocks.set(-62)
        clocks.pass(1)
        session.deliver(queued)
        #expect(recorder.reports.isEmpty)
        clocks.pass(1)
        let fresh = measured(0.2)
        session.deliver(fresh)
        #expect(recorder.reports == [fresh])
    }

    @Test func aPositionOfAnotherEpochOfTheWallClockIsNeverTheGuests() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        recorder.forget()
        // Dated far ahead of the wall clock, or far behind it, a position is
        // not a measurement of now: ahead of it cannot be told from a clock
        // that has since been set back.
        session.deliver(fix(at: clocks.wallSeconds + 86_400))
        #expect(recorder.reports.isEmpty)
        // Behind it is only old, which the receiver weighs.
        let old = fix(at: clocks.wallSeconds - 86_400)
        session.deliver(old)
        #expect(recorder.reports == [old])
    }

    // MARK: The class of a position

    @Test func aPositionOfTheOtherClassIsNeverTheGuests() {
        let (session, recorder) = ready(.precise)
        session.receiverPower(true)
        session.deliver(fix(approximate: true))
        #expect(recorder.reports.isEmpty)

        session.update(enabled: true, authorization: .approximate, foreground: true, running: true)
        clocks.pass(1)
        session.deliver(measured(0.5, approximate: false))
        #expect(recorder.reports.isEmpty)
        let area = measured(0.5, approximate: true)
        session.deliver(area)
        #expect(recorder.reports == [area])
    }

    @Test func aChangeOfAccuracyDropsTheHeldPositionBeforeTheNextOne() {
        let (session, recorder) = ready(.precise)
        session.receiverPower(true)
        session.deliver(fix())
        recorder.forget()
        session.update(enabled: true, authorization: .approximate, foreground: true, running: true)
        clocks.pass(1)
        let area = measured(0.5, approximate: true)
        session.deliver(area)
        #expect(recorder.events == [.clear, .report(area)])
        // Reading goes on across the change.
        #expect(session.isLocating && recorder.starts == 0 && recorder.stops == 0)
    }

    @Test func aChangeOfAuthorizationThatEndsTheReadingDropsThePositionOnce() {
        let (session, recorder) = ready(.precise)
        session.receiverPower(true)
        session.deliver(fix())
        recorder.forget()
        session.update(enabled: true, authorization: .denied, foreground: true, running: true)
        #expect(recorder.events == [.stop, .clear] || recorder.events == [.clear, .stop])
        #expect(recorder.clears == 1)
    }

    @Test func aPositionIsPassedOnWholeAndInOrder() {
        let (session, recorder) = ready()
        session.receiverPower(true)
        let first = LocationFix(
            utcNanoseconds: 1, latitude: 1, longitude: 2, approximate: false, altitude: 3, ellipsoidalAltitude: 4,
            horizontalAccuracy: 5, verticalAccuracy: 6, speed: 7, speedAccuracy: 8, course: 9, courseAccuracy: 10)
        let second = fix(at: 1_800_000_003)
        session.deliver(first)
        session.deliver(second)
        #expect(recorder.reports == [first, second])
    }
}

/// What a reading from iOS becomes: a field iOS marks invalid is left out,
/// never sent as zero.
struct LocationFixTests {
    private func reading(
        horizontal: Double = 6, vertical: Double = 4, speed: Double = 1.5, speedAccuracy: Double = 0.2,
        course: Double = 90, courseAccuracy: Double = 12, latitude: Double = 37.3349, longitude: Double = -122.009
    ) -> LocationReading {
        LocationReading(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000.25), latitude: latitude, longitude: longitude,
            altitude: 20, ellipsoidalAltitude: 52, horizontalAccuracy: horizontal, verticalAccuracy: vertical,
            speed: speed, speedAccuracy: speedAccuracy, course: course, courseAccuracy: courseAccuracy)
    }

    @Test func aFullReadingKeepsEveryField() throws {
        let fix = try #require(LocationFix(reading(), approximate: false))
        #expect(fix.utcNanoseconds == 1_800_000_000_250_000_000)
        #expect(fix.latitude == 37.3349 && fix.longitude == -122.009)
        #expect(!fix.approximate)
        #expect(fix.altitude == 20 && fix.ellipsoidalAltitude == 52 && fix.verticalAccuracy == 4)
        #expect(fix.horizontalAccuracy == 6)
        #expect(fix.speed == 1.5 && fix.speedAccuracy == 0.2)
        #expect(fix.course == 90 && fix.courseAccuracy == 12)
    }

    @Test func theClassIsWhateverTheCallerSaysIOSGrantedAtDelivery() throws {
        #expect(try #require(LocationFix(reading(), approximate: true)).approximate)
    }

    @Test func aNegativeVerticalAccuracyTakesTheAltitudesWithIt() throws {
        let fix = try #require(LocationFix(reading(vertical: -1), approximate: false))
        #expect(fix.altitude == nil && fix.ellipsoidalAltitude == nil && fix.verticalAccuracy == nil)
        #expect(fix.horizontalAccuracy == 6)
    }

    @Test func aNegativeSpeedOrCourseIsLeftOutWithItsAccuracy() throws {
        let fix = try #require(LocationFix(reading(speed: -1, speedAccuracy: 0.2, course: -1, courseAccuracy: 3), approximate: false))
        #expect(fix.speed == nil && fix.speedAccuracy == nil)
        #expect(fix.course == nil && fix.courseAccuracy == nil)
    }

    @Test func aValidValueWithAnInvalidAccuracyKeepsTheValueOnly() throws {
        let fix = try #require(LocationFix(reading(speedAccuracy: -1, courseAccuracy: -1), approximate: false))
        #expect(fix.speed == 1.5 && fix.speedAccuracy == nil)
        #expect(fix.course == 90 && fix.courseAccuracy == nil)
    }

    @Test func aZeroIsAValueAndStays() throws {
        let fix = try #require(LocationFix(reading(speed: 0, course: 0), approximate: false))
        #expect(fix.speed == 0 && fix.course == 0)
    }

    @Test func aReadingWithoutAValidPositionIsNoFix() {
        #expect(LocationFix(reading(horizontal: -1), approximate: false) == nil)
        #expect(LocationFix(reading(horizontal: .nan), approximate: false) == nil)
        #expect(LocationFix(reading(latitude: 91), approximate: false) == nil)
        #expect(LocationFix(reading(latitude: .nan), approximate: false) == nil)
        #expect(LocationFix(reading(longitude: 181), approximate: false) == nil)
        #expect(LocationFix(reading(longitude: -180.5), approximate: false) == nil)
    }

    @Test func theHemispheresAndTheEdgesAreKept() throws {
        let south = try #require(LocationFix(reading(latitude: -33.8568, longitude: 151.2153), approximate: false))
        #expect(south.latitude == -33.8568 && south.longitude == 151.2153)
        #expect(LocationFix(reading(latitude: 90, longitude: -180), approximate: false) != nil)
    }

    @Test func nonFiniteOptionalValuesAreLeftOut() throws {
        var odd = reading()
        odd.altitude = .nan
        odd.speed = .infinity
        let fix = try #require(LocationFix(odd, approximate: false))
        #expect(fix.altitude == nil)
        #expect(fix.ellipsoidalAltitude == 52)
        #expect(fix.speed == nil && fix.speedAccuracy == nil)
    }
}

struct LocationAuthorizationTests {
    @Test func onlyAllowedAccessReadsAndOnlyReducedAccessIsApproximate() {
        let all: [LocationAuthorization] = [.notDetermined, .servicesOff, .restricted, .denied, .precise, .approximate]
        #expect(all.filter(\.allowsLocating) == [.precise, .approximate])
        #expect(all.filter(\.isApproximate) == [.approximate])
        #expect(all.filter(\.refuses) == [.servicesOff, .restricted, .denied])
    }

    private let host = HostDevice(
        name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    @Test func theChoiceIsOffForANewGuestAndForOneStoredBefore() throws {
        #expect(!Guest.fresh(on: host).location)
        let before = Data(#"{"cores":2,"memoryMiB":1024,"capacityGiB":8,"microphone":true,"includeInBackups":false}"#.utf8)
        #expect(try JSONDecoder().decode(Guest.self, from: before).location == false)
    }

    @Test func theChoiceIsKeptAsChosenThroughSaveAndErase() throws {
        var guest = Guest.fresh(on: host)
        guest.location = true
        let saved = try JSONEncoder().encode(guest)
        #expect(try JSONDecoder().decode(Guest.self, from: saved).location)
        #expect(try JSONDecoder().decode(Guest.self, from: JSONEncoder().encode(guest.erased)).location)
        guest.location = false
        #expect(try JSONDecoder().decode(Guest.self, from: JSONEncoder().encode(guest)).location == false)
    }
}
