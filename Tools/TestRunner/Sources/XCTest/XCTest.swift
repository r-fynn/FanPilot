@_exported import Foundation

// Minimal XCTest stand-in: just the API surface FanPilot's tests use.

struct UnwrapFailed: Error {}

public struct XCTSkip: Error, CustomStringConvertible {
    public let description: String
    public init(_ message: String = "") { description = message }
}

public enum XCTRun {
    nonisolated(unsafe) public static var failures: [String] = []
    static let lock = NSLock()
    static func fail(_ msg: String, _ file: StaticString, _ line: UInt) {
        lock.lock(); defer { lock.unlock() }
        failures.append("\(URL(fileURLWithPath: "\(file)").lastPathComponent):\(line): \(msg)")
    }
}

open class XCTestCase: NSObject {
    public var continueAfterFailure = true
    public required override init() {}
    open func setUp() {}
    open func tearDown() {}
    open func setUpWithError() throws {}
    open func tearDownWithError() throws {}

    public func expectation(description: String) -> XCTestExpectation { XCTestExpectation(description: description) }

    public func wait(for expectations: [XCTestExpectation], timeout: TimeInterval,
                     file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while !expectations.allSatisfy(\.isFulfilled) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        for e in expectations where !e.isFulfilled {
            XCTRun.fail("expectation timed out: \(e.description)", file, line)
        }
    }
}

public final class XCTestExpectation: @unchecked Sendable {
    public let description: String
    public var expectedFulfillmentCount = 1
    public var assertForOverFulfill = true  // accepted, not enforced
    private var count = 0
    private let lock = NSLock()
    init(description: String) { self.description = description }
    public func fulfill() { lock.lock(); count += 1; lock.unlock() }
    var isFulfilled: Bool { lock.lock(); defer { lock.unlock() }; return count >= expectedFulfillmentCount }
}

private func note(_ m: @autoclosure () -> String) -> String { let s = m(); return s.isEmpty ? "" : " - \(s)" }

public func XCTFail(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTRun.fail("failed\(note(message))", file, line)
}

public func XCTSkipIf(_ cond: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                      file: StaticString = #filePath, line: UInt = #line) throws {
    if try cond() { throw XCTSkip(message()) }
}

public func XCTUnwrap<T>(_ e: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "",
                         file: StaticString = #filePath, line: UInt = #line) throws -> T {
    guard let v = try e() else {
        XCTRun.fail("XCTUnwrap got nil\(note(message()))", file, line)
        throw UnwrapFailed()
    }
    return v
}

private func check(_ ok: () throws -> Bool, _ what: () -> String, _ message: () -> String,
                   _ file: StaticString, _ line: UInt) {
    do { if try !ok() { XCTRun.fail("\(what())\(note(message()))", file, line) } }
    catch { XCTRun.fail("threw \(error)\(note(message()))", file, line) }
}

public func XCTAssert(_ e: @autoclosure () throws -> Bool, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    check(e, { "XCTAssert failed" }, m, file, line)
}
public func XCTAssertTrue(_ e: @autoclosure () throws -> Bool, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    check(e, { "XCTAssertTrue failed" }, m, file, line)
}
public func XCTAssertFalse(_ e: @autoclosure () throws -> Bool, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    check({ try !e() }, { "XCTAssertFalse failed" }, m, file, line)
}
public func XCTAssertNil<T>(_ e: @autoclosure () throws -> T?, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    var v: T?
    check({ v = try e(); return v == nil }, { "XCTAssertNil failed: \(String(describing: v!))" }, m, file, line)
}
public func XCTAssertNotNil<T>(_ e: @autoclosure () throws -> T?, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    check({ try e() != nil }, { "XCTAssertNotNil failed" }, m, file, line)
}

private func compare<T>(_ a: () throws -> T, _ b: () throws -> T, _ op: String, _ ok: (T, T) -> Bool,
                        _ m: () -> String, _ file: StaticString, _ line: UInt) {
    var x: T?, y: T?
    check({ x = try a(); y = try b(); return ok(x!, y!) },
          { "XCTAssert\(op) failed: (\(String(describing: x!))) vs (\(String(describing: y!)))" }, m, file, line)
}

public func XCTAssertEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    compare(a, b, "Equal", ==, m, file, line)
}
public func XCTAssertEqual<T: FloatingPoint>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, accuracy: T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    compare(a, b, "Equal(accuracy: \(accuracy))", { abs($0 - $1) <= accuracy }, m, file, line)
}
public func XCTAssertNotEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    compare(a, b, "NotEqual", !=, m, file, line)
}
public func XCTAssertLessThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    compare(a, b, "LessThan", <, m, file, line)
}
public func XCTAssertLessThanOrEqual<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    compare(a, b, "LessThanOrEqual", <=, m, file, line)
}
public func XCTAssertGreaterThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    compare(a, b, "GreaterThan", >, m, file, line)
}
public func XCTAssertGreaterThanOrEqual<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    compare(a, b, "GreaterThanOrEqual", >=, m, file, line)
}

public func XCTAssertThrowsError<T>(_ e: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line, _ handler: (Error) -> Void = { _ in }) {
    do { _ = try e(); XCTRun.fail("XCTAssertThrowsError: no error thrown\(note(m()))", file, line) }
    catch { handler(error) }
}
public func XCTAssertNoThrow<T>(_ e: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    do { _ = try e() } catch { XCTRun.fail("XCTAssertNoThrow: threw \(error)\(note(m()))", file, line) }
}

// MARK: runner

public struct TestEntry {
    public let suite: String, name: String
    public let make: () -> XCTestCase
    public let run: (XCTestCase) throws -> Void
    public init(_ suite: String, _ name: String, _ make: @escaping () -> XCTestCase, _ run: @escaping (XCTestCase) throws -> Void) {
        (self.suite, self.name, self.make, self.run) = (suite, name, make, run)
    }
}

public func runTests(_ entries: [TestEntry], filter: String?) -> Int32 {
    var passed = 0, failed: [String] = [], skipped = 0
    let start = Date()
    for t in entries where filter.map({ "\(t.suite).\(t.name)".contains($0) }) ?? true {
        XCTRun.failures = []
        let tc = t.make()
        var skip: String?
        do {
            try tc.setUpWithError(); tc.setUp()
            defer { tc.tearDown(); try? tc.tearDownWithError() }
            try t.run(tc)
        } catch let s as XCTSkip { skip = s.description }
        catch is UnwrapFailed {}
        catch { XCTRun.fail("threw \(error)", "?", 0) }
        let id = "\(t.suite).\(t.name)"
        if !XCTRun.failures.isEmpty {
            failed.append(id); print("FAIL \(id)"); XCTRun.failures.forEach { print("    \($0)") }
        } else if let s = skip { skipped += 1; print("skip \(id): \(s)") }
        else { passed += 1 }
    }
    print(String(format: "\n%d passed, %d failed, %d skipped in %.1fs", passed, failed.count, skipped, Date().timeIntervalSince(start)))
    return failed.isEmpty ? 0 : 1
}
