import XCTest
@testable import StarterCore

final class ChatStartTests: XCTestCase {
    func testEveryChannelCombinationAndPermissions() {
        let options: [Bool?] = [true, false, nil]
        for chat in options {
            for telegram in options {
                for paired in options {
                    for saved in options {
                        let count = paired.map { $0 ? 1 : 0 }
                        let facts = Facts(telegram: telegram, phonesPaired: count, phoneSwitchSaved: saved, chat: chat)
                        let owner = HostStatus(instanceID: "t", pid: terminal.pid, startTime: terminal.startTime,
                                               ownerKind: .terminalChat, telegram: telegram, phonesPaired: count,
                                               phoneSwitchSaved: saved, chat: chat)
                        let reachable = chat == true || telegram == true || (paired == true && saved == true)
                        let unknown = [chat, telegram, paired, saved].contains(nil)
                        let need: StartNeed? = reachable ? nil : (unknown ? .notKnown : .channel)
                        for running in [nil, owner] {
                            func check(_ adoption: Adoption) -> StartNeed? {
                                Checks.mayStartOrdinary(adoption, running: running, facts: running == nil ? facts : nil)
                            }
                            XCTAssertEqual(check(adopted()), need)
                            XCTAssertEqual(check(adopted(consent: false)), .consent)
                            XCTAssertEqual(check(adopted(permissions: nil)), .permissions)
                        }
                        let records = Records(adoption: .value(adopted()))
                        let obs = Observations(now: 5, answering: owner)
                        let result = Requests.beginMove(instance: "t", whenIdle: false, records, obs, fresh: fresh())
                        if let need { XCTAssertEqual(result, .refused(.needs(need))) }
                        else if case .record(let op) = result { XCTAssertEqual(op.kind, .move) }
                        else { XCTFail("Could not move a reachable assistant") }
                    }
                }
            }
        }
    }
}
