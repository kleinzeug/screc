#if SELF_UPDATE
import Testing
@testable import screc

@Suite struct UpdaterTests {
    @Test func versionsAreThoseOfTheBuild() {
        // As tools/version.sh counts.
        #expect(Updater.version(described: "v1.1.0-113-g2fdfd7d") == "1.1.113")
        #expect(Updater.version(described: "v1.2.3-4-gabc") == "1.2.7")
        #expect(Updater.version(described: "v2.0.0-0-gabc") == "2.0.0")
        #expect(Updater.version(described: "2fdfd7d") == nil)
        #expect(Updater.version(described: "v1.1-3-gabc") == nil)
    }

    @Test func onlyNewerOnesAreOffered() {
        #expect(Updater.isNewer("1.1.114", than: "1.1.113"))
        #expect(Updater.isNewer("1.1.100", than: "1.1.99"))
        #expect(Updater.isNewer("1.2.0", than: "1.1.400"))
        #expect(!Updater.isNewer("1.1.113", than: "1.1.113"))
        // A build of changes that are not on GitHub yet.
        #expect(!Updater.isNewer("1.1.113", than: "1.1.120"))
        #expect(!Updater.isNewer("", than: "1.1.0"))
    }
}
#endif
