import Foundation

/// Something the user taught: a name and what to do, in words, so it still works when the
/// screen is laid out differently.
public struct Job: Codable, Equatable, Identifiable, Sendable {
    public var name: String
    public var steps: [String]
    public var id: String { name }

    public init(name: String, steps: [String]) {
        self.name = name
        self.steps = steps
    }
}

/// The jobs the user taught, kept in one file on the phone.
@MainActor
public final class JobBook {
    public private(set) var jobs: [Job] = []
    public var onChange: (([Job]) -> Void)?

    private let file: URL?

    /// Without a file the jobs last as long as the object.
    public init(file: URL? = nil) {
        self.file = file
        guard let file, let data = try? Data(contentsOf: file) else { return }
        if let jobs = try? JSONDecoder().decode([Job].self, from: data) {
            self.jobs = jobs
        } else {
            // Never overwrite what could not be read.
            try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("damaged-\(Int(Date().timeIntervalSince1970))"))
        }
    }

    /// Adds the job, or replaces the one with this name. False when it could not be stored.
    public func save(_ job: Job) -> Bool {
        var next = jobs
        if let index = next.firstIndex(where: { Self.simple($0.name) == Self.simple(job.name) }) {
            next[index] = job
        } else {
            next.append(job)
        }
        return store(next)
    }

    @discardableResult
    public func remove(_ name: String) -> Bool { store(jobs.filter { $0.name != name }) }

    /// The job with this name, or the only one whose name is close to it.
    public func find(_ name: String) -> Job? {
        let wanted = Self.simple(name)
        guard !wanted.isEmpty else { return nil }
        if let job = jobs.first(where: { Self.simple($0.name) == wanted }) { return job }
        let near = jobs.filter { Self.simple($0.name).contains(wanted) || wanted.contains(Self.simple($0.name)) }
        return near.count == 1 ? near[0] : nil
    }

    private func store(_ next: [Job]) -> Bool {
        if let file {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(next).write(to: file, options: .atomic)
            } catch {
                return false
            }
        }
        jobs = next
        onChange?(next)
        return true
    }

    private static func simple(_ text: String) -> String {
        RiskCheck.plain(text).lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
