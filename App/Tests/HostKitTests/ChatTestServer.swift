import ChatTestSupport
import Darwin
import Foundation
import XCTest
@testable import HostKit

typealias ChatObject = [String: Any]

final class ChatTestClock {
    private struct Job {
        let when: Double
        let queue: DispatchQueue
        let work: DispatchWorkItem
    }
    private let lock = NSLock()
    private var time = 0.0
    private var jobs: [Job] = []

    var clock: ChatClock {
        ChatClock(now: { self.lock.withLock { self.time } }, schedule: { queue, delay, work in
            self.lock.withLock {
                self.jobs.removeAll { $0.work.isCancelled }
                self.jobs.append(Job(when: self.time + delay, queue: queue, work: work))
            }
        })
    }

    var waits: [Double] {
        lock.withLock { jobs.filter { !$0.work.isCancelled }.map { $0.when - time } }
    }

    func advance(_ seconds: Double) {
        let due: [Job] = lock.withLock {
            time += seconds
            let ready = jobs.filter { $0.when <= time && !$0.work.isCancelled }
            jobs.removeAll { $0.when <= time || $0.work.isCancelled }
            return ready
        }
        for job in due {
            job.queue.async(execute: job.work)
            job.queue.sync {}
        }
    }
}

final class ChatTestServer: ChatTestListener {
    let target = AssistantTarget(installationID: "test", profileID: "default",
                                 generation: "11111111-1111-4111-8111-111111111111")
    let lines: [Data]
    let clock = ChatTestClock()
    override init(listen: Bool = true) throws {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "app-chat-contract", withExtension: "jsonl",
                                                  subdirectory: "Resources"))
        lines = try Data(contentsOf: file).split(separator: 10).map { Data($0) }
        try super.init(listen: listen)
    }

    func fixture(_ i: Int) throws -> ChatObject {
        try XCTUnwrap(JSONSerialization.jsonObject(with: lines[i]) as? ChatObject)
    }

    func greet(_ i: Int = 0) throws {
        try accept()
        try send(lines[i] + Data([10]))
    }

    func request(cursor: String?, epoch: Int = 6) throws -> String {
        let object = try readRequest()
        XCTAssertEqual(object["type"] as? String, "history")
        XCTAssertEqual(object["limit"] as? Int, 60)
        XCTAssertEqual(object["epoch"] as? Int, epoch)
        XCTAssertEqual(object["target"] as? [String: String], ["profile": target.profileID, "generation": target.generation])
        XCTAssertEqual(object["cursor"] as? String, cursor)
        return try XCTUnwrap(object["ref"] as? String)
    }
}
