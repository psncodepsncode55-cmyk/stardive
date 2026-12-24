import Foundation
import GeminiAgent
import RunnerClient

/// The iCTRL runner's errors in the user's words.
enum PhoneErrors {
    static let agent = LiveAgent.Errors(refusal: { error in
        if case RunnerError.rpc(_, let message) = error { return message }
        return nil
    }, explain: explain)

    @Sendable static func explain(_ error: Error) -> String {
        guard let runner = error as? RunnerError else { return error.localizedDescription }
        switch runner {
        case .unreachable: return "برنامج iCTRL مو شغال. افتحه من الشاشة الرئيسية وارجع."
        case .timeout: return "iCTRL تأخر وايد وما رد."
        case .phoneLocked: return "التلفون مقفل. افتحه أول."
        case .notPaired, .unauthorized: return "لازم توافق على ربط iCTRL من جديد. وقف وشغل."
        case .pairingDenied: return "ما انقبل الربط مع iCTRL."
        default: return runner.errorDescription ?? "\(runner)"
        }
    }
}