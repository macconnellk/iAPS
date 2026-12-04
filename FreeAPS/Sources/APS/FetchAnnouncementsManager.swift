import Combine
import Foundation
import SwiftDate
import Swinject
import UIKit

protocol FetchAnnouncementsManager {}

final class BaseFetchAnnouncementsManager: FetchAnnouncementsManager, Injectable {
    private enum Config {
        static let loopFetchMinInterval: TimeInterval = 60
        static let inFlightExpiry: TimeInterval = 180
    }

    private let processQueue = DispatchQueue(label: "BaseFetchAnnouncementsManager.processQueue")
    @Injected() var announcementsStorage: AnnouncementsStorage!
    @Injected() var nightscoutManager: NightscoutManager!
    @Injected() var apsManager: APSManager!
    @Injected() var settingsManager: SettingsManager!
    @Injected() var broadcaster: Broadcaster!

    private var lifetime = Lifetime()
    private let timer = DispatchTimer(timeInterval: 4.minutes.timeInterval)
    private let shouldFetch = PassthroughSubject<Bool, Never>()

    private var fetchStartedAt: Date?
    private var lastFetchStart: Date = .distantPast
    private let taskLock = NSLock()
    private var fetchTaskID: UIBackgroundTaskIdentifier = .invalid

    init(resolver: Resolver) {
        injectServices(resolver)
        subscribe()
    }

    private func subscribe() {
        // A locked phone's timer barely advances, but the loop runs on every CGM and pump wake,
        // so each successful loop also checks for remote commands within their 10-minute life.
        let loopTrigger = apsManager.lastLoopDateSubject
            .receive(on: processQueue)
            .filter { _ in
                self.settingsManager.settings.nightscoutFetchEnabled &&
                    Date().timeIntervalSince(self.lastFetchStart) >= Config.loopFetchMinInterval
            }
            .map { _ in "loop" }

        timer.publisher
            .receive(on: processQueue)
            .map { _ in "timer" }
            .merge(with: loopTrigger)
            .filter { trigger in
                if let started = self.fetchStartedAt, Date().timeIntervalSince(started) < Config.inFlightExpiry {
                    debug(.nightscout, "Announcement fetch (\(trigger)) skipped: previous fetch in flight")
                    return false
                }
                return true
            }
            .flatMap { trigger -> AnyPublisher<[Announcement], Never> in
                guard self.settingsManager.settings.allowAnnouncements else {
                    return Just([]).eraseToAnyPublisher()
                }
                self.fetchStartedAt = Date()
                self.lastFetchStart = Date()
                self.beginFetchTask()
                debug(.nightscout, "FetchAnnouncementsManager heartbeat")
                debug(.nightscout, "Announcement fetch trigger: \(trigger)")
                debug(
                    .nightscout,
                    "Start fetching announcements, time: \(Date.now.formatted(date: .omitted, time: .shortened))"
                ) // Add timestamp for debugging of the remote command delay
                return self.nightscoutManager.fetchAnnouncements()
                    .handleEvents(
                        receiveCompletion: { _ in self.processQueue.async { self.finishFetch() } },
                        receiveCancel: { self.processQueue.async { self.finishFetch() } }
                    )
                    .eraseToAnyPublisher()
            }
            .receive(on: processQueue)
            .sink { announcements in
                let futureEntries = announcements.filter({ $0.createdAt > Date.now })
                // Delete future entries
                if !futureEntries.isEmpty {
                    debug(.nightscout, "Future Announcements found")
                    self.nightscoutManager.deleteAnnouncements()
                }

                guard let last = announcements
                    .filter({ $0.createdAt < Date.now })
                    .sorted(by: { $0.createdAt < $1.createdAt })
                    .last
                else { return }

                self.announcementsStorage.storeAnnouncements([last], enacted: false)

                if self.settingsManager.settings.allowAnnouncements, let recent = self.announcementsStorage.recent(),
                   recent.action != nil
                {
                    debug(
                        .nightscout,
                        "New announcements found, time: \(Date.now.formatted(date: .omitted, time: .shortened))"
                    ) // Add timestamp for debugging of remote commnand delay
                    self.apsManager.enactAnnouncement(recent)
                }
            }
            .store(in: &lifetime)

        shouldFetch
            .removeDuplicates()
            .receive(on: processQueue)
            .sink { shouldFetch in
                if shouldFetch {
                    self.timer.fire()
                    self.timer.resume()
                } else {
                    self.timer.suspend()
                }
            }
            .store(in: &lifetime)

        broadcaster.register(SettingsObserver.self, observer: self)
        settingsDidChange(settingsManager.settings)
    }

    private func finishFetch() {
        fetchStartedAt = nil
        endFetchTask()
    }

    private func beginFetchTask() {
        endFetchTask()
        let id = UIApplication.shared.beginBackgroundTask(withName: "Fetch announcements") { [weak self] in
            self?.endFetchTask()
        }
        taskLock.lock()
        fetchTaskID = id
        taskLock.unlock()
    }

    private func endFetchTask() {
        taskLock.lock()
        let id = fetchTaskID
        fetchTaskID = .invalid
        taskLock.unlock()
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
        }
    }
}

extension BaseFetchAnnouncementsManager: SettingsObserver {
    func settingsDidChange(_ settings: FreeAPSSettings) {
        shouldFetch.send(settings.nightscoutFetchEnabled)
    }
}
