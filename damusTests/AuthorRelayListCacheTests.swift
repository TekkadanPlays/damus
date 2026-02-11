//
//  AuthorRelayListCacheTests.swift
//  damusTests
//
//  Tests for the AuthorRelayListCache actor which caches NIP-65 relay lists
//  for other authors to support the outbox model.
//

import XCTest
@testable import damus

final class AuthorRelayListCacheTests: XCTestCase {

    // MARK: - Helpers

    /// Creates a test pubkey from a short hex suffix, zero-padded to 64 characters.
    private func testPubkey(_ hex: String) -> Pubkey {
        let padded = String(repeating: "0", count: max(0, 64 - hex.count)) + hex
        return Pubkey(hex: padded)!
    }

    /// Creates a simple NIP-65 relay list with the given relay URLs (all readWrite).
    private func makeRelayList(_ urls: [String]) -> NIP65.RelayList {
        let items = urls.compactMap { urlString -> NIP65.RelayList.RelayItem? in
            guard let url = RelayURL(urlString) else { return nil }
            return NIP65.RelayList.RelayItem(url: url, rwConfiguration: .readWrite)
        }
        return NIP65.RelayList(relays: items)
    }

    /// Creates a relay list with explicit read/write markers.
    private func makeRelayListWithMarkers(_ entries: [(String, NIP65.RelayList.RelayItem.RWConfiguration)]) -> NIP65.RelayList {
        let items = entries.compactMap { (urlString, rw) -> NIP65.RelayList.RelayItem? in
            guard let url = RelayURL(urlString) else { return nil }
            return NIP65.RelayList.RelayItem(url: url, rwConfiguration: rw)
        }
        return NIP65.RelayList(relays: items)
    }

    // MARK: - Tests

    /// Verifies that a freshly created cache has no entries.
    func testEmptyCacheReturnsNil() async {
        let cache = AuthorRelayListCache(maxEntries: 10)
        let pk = testPubkey("01")

        let writeRelays = await cache.getWriteRelays(for: pk)
        let readRelays = await cache.getReadRelays(for: pk)
        let hasCached = await cache.hasCachedEntry(for: pk)

        XCTAssertNil(writeRelays)
        XCTAssertNil(readRelays)
        XCTAssertFalse(hasCached)
    }

    /// Verifies that storing and retrieving a relay list works.
    func testStoreAndRetrieve() async {
        let cache = AuthorRelayListCache(maxEntries: 10)
        let pk = testPubkey("02")
        let list = makeRelayList(["wss://relay1.example.com", "wss://relay2.example.com"])

        await cache.store(pubkey: pk, relayList: list)

        let writeRelays = await cache.getWriteRelays(for: pk)
        let readRelays = await cache.getReadRelays(for: pk)
        let hasCached = await cache.hasCachedEntry(for: pk)

        XCTAssertNotNil(writeRelays)
        XCTAssertEqual(writeRelays?.count, 2)
        XCTAssertNotNil(readRelays)
        XCTAssertEqual(readRelays?.count, 2)
        XCTAssertTrue(hasCached)
    }

    /// Verifies that read/write markers are respected.
    func testReadWriteMarkers() async {
        let cache = AuthorRelayListCache(maxEntries: 10)
        let pk = testPubkey("03")
        let list = makeRelayListWithMarkers([
            ("wss://write-only.example.com", .write),
            ("wss://read-only.example.com", .read),
            ("wss://both.example.com", .readWrite),
        ])

        await cache.store(pubkey: pk, relayList: list)

        let writeRelays = await cache.getWriteRelays(for: pk)
        let readRelays = await cache.getReadRelays(for: pk)

        // Write relays: write-only + both
        XCTAssertEqual(writeRelays?.count, 2)
        XCTAssertTrue(writeRelays?.contains(where: { $0.absoluteString.contains("write-only") }) ?? false)
        XCTAssertTrue(writeRelays?.contains(where: { $0.absoluteString.contains("both") }) ?? false)

        // Read relays: read-only + both
        XCTAssertEqual(readRelays?.count, 2)
        XCTAssertTrue(readRelays?.contains(where: { $0.absoluteString.contains("read-only") }) ?? false)
        XCTAssertTrue(readRelays?.contains(where: { $0.absoluteString.contains("both") }) ?? false)
    }

    /// Verifies that LRU eviction removes the oldest entry when capacity is exceeded.
    func testLRUEviction() async {
        let cache = AuthorRelayListCache(maxEntries: 3)

        let pk1 = testPubkey("10")
        let pk2 = testPubkey("20")
        let pk3 = testPubkey("30")
        let pk4 = testPubkey("40")

        await cache.store(pubkey: pk1, relayList: makeRelayList(["wss://r1.example.com"]))
        await cache.store(pubkey: pk2, relayList: makeRelayList(["wss://r2.example.com"]))
        await cache.store(pubkey: pk3, relayList: makeRelayList(["wss://r3.example.com"]))

        // Cache is at capacity (3). Adding pk4 should evict pk1 (oldest).
        await cache.store(pubkey: pk4, relayList: makeRelayList(["wss://r4.example.com"]))

        let count = await cache.count
        XCTAssertEqual(count, 3)

        let hasPk1 = await cache.hasCachedEntry(for: pk1)
        let hasPk4 = await cache.hasCachedEntry(for: pk4)
        XCTAssertFalse(hasPk1, "pk1 should have been evicted")
        XCTAssertTrue(hasPk4, "pk4 should be present")
    }

    /// Verifies that accessing an entry promotes it in the LRU order.
    func testLRUPromotion() async {
        let cache = AuthorRelayListCache(maxEntries: 3)

        let pk1 = testPubkey("10")
        let pk2 = testPubkey("20")
        let pk3 = testPubkey("30")
        let pk4 = testPubkey("40")

        await cache.store(pubkey: pk1, relayList: makeRelayList(["wss://r1.example.com"]))
        await cache.store(pubkey: pk2, relayList: makeRelayList(["wss://r2.example.com"]))
        await cache.store(pubkey: pk3, relayList: makeRelayList(["wss://r3.example.com"]))

        // Access pk1 to promote it (it was the oldest)
        _ = await cache.getWriteRelays(for: pk1)

        // Now adding pk4 should evict pk2 (the new oldest), not pk1
        await cache.store(pubkey: pk4, relayList: makeRelayList(["wss://r4.example.com"]))

        let hasPk1 = await cache.hasCachedEntry(for: pk1)
        let hasPk2 = await cache.hasCachedEntry(for: pk2)
        XCTAssertTrue(hasPk1, "pk1 should still be present after promotion")
        XCTAssertFalse(hasPk2, "pk2 should have been evicted as the oldest")
    }

    /// Verifies that storeEmpty records an entry so hasCachedEntry returns true.
    func testStoreEmpty() async {
        let cache = AuthorRelayListCache(maxEntries: 10)
        let pk = testPubkey("05")

        await cache.storeEmpty(pubkey: pk)

        let hasCached = await cache.hasCachedEntry(for: pk)
        let writeRelays = await cache.getWriteRelays(for: pk)

        XCTAssertTrue(hasCached, "Empty entry should still be cached")
        XCTAssertNotNil(writeRelays)
        XCTAssertEqual(writeRelays?.count, 0, "Empty relay list should have zero relays")
    }

    /// Verifies that clear removes all entries.
    func testClear() async {
        let cache = AuthorRelayListCache(maxEntries: 10)
        let pk = testPubkey("06")

        await cache.store(pubkey: pk, relayList: makeRelayList(["wss://r.example.com"]))
        await cache.clear()

        let count = await cache.count
        let hasCached = await cache.hasCachedEntry(for: pk)

        XCTAssertEqual(count, 0)
        XCTAssertFalse(hasCached)
    }

    /// Verifies that storing the same pubkey twice updates the entry rather than duplicating.
    func testOverwrite() async {
        let cache = AuthorRelayListCache(maxEntries: 10)
        let pk = testPubkey("07")

        await cache.store(pubkey: pk, relayList: makeRelayList(["wss://old.example.com"]))
        await cache.store(pubkey: pk, relayList: makeRelayList(["wss://new.example.com"]))

        let count = await cache.count
        let writeRelays = await cache.getWriteRelays(for: pk)

        XCTAssertEqual(count, 1, "Should not duplicate entries for the same pubkey")
        XCTAssertEqual(writeRelays?.count, 1)
        XCTAssertTrue(writeRelays?.first?.absoluteString.contains("new") ?? false)
    }
}
