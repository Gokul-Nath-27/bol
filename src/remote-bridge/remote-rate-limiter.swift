import Foundation

final class RateLimiter {
	struct Policy {
		var requestsPerSecond = 30.0
		var burst = 60.0
		var maxAuthFailures = 5
		var failureWindow: TimeInterval = 60
		var lockout: TimeInterval = 300
	}

	enum Verdict: Equatable {
		case allowed
		case tooManyRequests(retryAfter: Int)
	}

	private struct Bucket {
		var tokens: Double
		var updated: Date
		var failures: [Date] = []
		var lockedUntil: Date?
	}

	private let policy: Policy
	private let lock = NSLock()
	private var buckets: [String: Bucket] = [:]

	init(policy: Policy = Policy()) { self.policy = policy }

	func check(peer: String, now: Date = Date()) -> Verdict {
		lock.lock()
		defer { lock.unlock() }
		var bucket = buckets[peer] ?? Bucket(tokens: policy.burst, updated: now)
		defer { buckets[peer] = bucket }
		if let until = bucket.lockedUntil {
			if until > now { return .tooManyRequests(retryAfter: Int(until.timeIntervalSince(now).rounded(.up))) }
			bucket.lockedUntil = nil
			bucket.failures = []
		}
		bucket.tokens = min(
			policy.burst, bucket.tokens + now.timeIntervalSince(bucket.updated) * policy.requestsPerSecond)
		bucket.updated = now
		guard bucket.tokens >= 1 else { return .tooManyRequests(retryAfter: 1) }
		bucket.tokens -= 1
		return .allowed
	}

	func recordAuthFailure(peer: String, now: Date = Date()) {
		lock.lock()
		defer { lock.unlock() }
		var bucket = buckets[peer] ?? Bucket(tokens: policy.burst, updated: now)
		bucket.failures = bucket.failures.filter { now.timeIntervalSince($0) < policy.failureWindow } + [now]
		if bucket.failures.count >= policy.maxAuthFailures {
			bucket.lockedUntil = now.addingTimeInterval(policy.lockout)
		}
		buckets[peer] = bucket
	}

	func recordAuthSuccess(peer: String) {
		lock.lock()
		defer { lock.unlock() }
		buckets[peer]?.failures = []
	}
}
