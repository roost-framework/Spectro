import Foundation
import Logging
import Testing
@testable import Spectro

/// Tests for the Ecto-style NotLoaded assertion behavior.
/// These are unit tests — no database needed.
@Suite("NotLoaded Assertions")
struct NotLoadedAssertionTests {

    @Test("isLoaded is false on fresh HasMany")
    func hasManyNotLoaded() {
        let wrapper = HasMany<TestPost>()
        #expect(wrapper.projectedValue.isLoaded == false)
    }

    @Test("isLoaded is true after setting wrappedValue")
    func hasManyLoadedAfterSet() {
        var wrapper = HasMany<TestPost>()
        wrapper.wrappedValue = []
        #expect(wrapper.projectedValue.isLoaded == true)
    }

    @Test("isLoaded is true after preload injection via projectedValue")
    func hasManyLoadedAfterInjection() {
        var wrapper = HasMany<TestPost>()
        wrapper.projectedValue = SpectroLazyRelation(
            loaded: [TestPost](),
            relationshipInfo: wrapper.projectedValue.relationshipInfo
        )
        #expect(wrapper.projectedValue.isLoaded == true)
    }

    @Test("isLoaded is false on fresh BelongsTo")
    func belongsToNotLoaded() {
        let wrapper = BelongsTo<TestUser>()
        #expect(wrapper.projectedValue.isLoaded == false)
    }

    @Test("isLoaded is true after setting BelongsTo wrappedValue")
    func belongsToLoadedAfterSet() {
        var wrapper = BelongsTo<TestUser>()
        wrapper.wrappedValue = nil
        #expect(wrapper.projectedValue.isLoaded == true)
    }

    @Test("isLoaded is false on fresh HasOne")
    func hasOneNotLoaded() {
        let wrapper = HasOne<TestUser>()
        #expect(wrapper.projectedValue.isLoaded == false)
    }

    @Test("isLoaded is true after setting HasOne wrappedValue")
    func hasOneLoadedAfterSet() {
        var wrapper = HasOne<TestUser>()
        wrapper.wrappedValue = nil
        #expect(wrapper.projectedValue.isLoaded == true)
    }

    @Test("isLoaded is false on fresh ManyToMany")
    func manyToManyNotLoaded() {
        let wrapper = ManyToMany<TestUser>()
        #expect(wrapper.projectedValue.isLoaded == false)
    }

    @Test("A read before loading is logged as an error naming the relationship")
    func notLoadedIsLogged() {
        final class Lines: @unchecked Sendable {
            let lock = NSLock()
            var lines: [String] = []
        }
        struct Handler: LogHandler {
            let sink: Lines
            var metadata: Logger.Metadata = [:]
            var logLevel: Logger.Level = .trace
            subscript(metadataKey key: String) -> Logger.Metadata.Value? {
                get { metadata[key] }
                set { metadata[key] = newValue }
            }
            func log(level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
                     source: String, file: String, function: String, line: UInt) {
                sink.lock.withLock { sink.lines.append("\(level) \(message)") }
            }
        }
        let sink = Lines()
        logRelationNotLoaded(kind: "HasMany", type: TestPost.self, to: Logger(label: "test") { _ in Handler(sink: sink) })
        #expect(sink.lines == ["error \(relationNotLoadedMessage(kind: "HasMany", type: TestPost.self))"])
        #expect(sink.lines[0].contains("HasMany<TestPost>"))
        #expect(sink.lines[0].contains("preload"))
    }

    @Test("isLoaded is true after setting ManyToMany wrappedValue")
    func manyToManyLoadedAfterSet() {
        var wrapper = ManyToMany<TestUser>()
        wrapper.wrappedValue = []
        #expect(wrapper.projectedValue.isLoaded == true)
    }
}
