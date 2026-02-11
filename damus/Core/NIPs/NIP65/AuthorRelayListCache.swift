//
//  AuthorRelayListCache.swift
//  damus
//
//  Caches NIP-65 relay lists (kind:10002) for other authors so the app
//  can resolve WRITE relays (outbox) and READ relays (inbox) on demand.
//  Used for outbox-model publishing, thread enrichment, and relay hints.
//

import Foundation

/// Thread-safe, LRU-evicting cache of other authors' NIP-65 relay lists.
///
/// Typical usage:
/// ```swift
/// let writeRelays = await cache.getWriteRelays(for: somePubkey)
/// ```
///
/// The cache fetches relay lists lazily via `SubscriptionManager` and
/// deduplicates in-flight requests so the same pubkey is never fetched
/// concurrently by multiple callers.
actor AuthorRelayListCache {

    // MARK: - Configuration

    /// Maximum number of cached relay lists before LRU eviction kicks in.
    private let maxEntries: Int

    // MARK: - Storage

    /// Cached relay lists keyed by author pubkey, ordered by access recency.
    private var cache: [(key: Pubkey, value: NIP65.RelayList)] = []

    /// Pubkeys currently being fetched, to avoid duplicate network requests.
    private var inFlight: Set<Pubkey> = []

    // MARK: - Initialization

    /// Creates a new cache with the given capacity.
    /// - Parameter maxEntries: The maximum number of author relay lists to keep cached. Defaults to 200.
    init(maxEntries: Int = 200) {
        self.maxEntries = maxEntries
    }

    // MARK: - Public API

    /// Returns the cached WRITE (outbox) relay URLs for the given author, or `nil` if not yet fetched.
    func getWriteRelays(for pubkey: Pubkey) -> [RelayURL]? {
        guard let list = getCachedList(for: pubkey) else { return nil }
        return list.relays.values
            .filter { $0.rwConfiguration.canWrite }
            .map { $0.url }
    }

    /// Returns the cached READ (inbox) relay URLs for the given author, or `nil` if not yet fetched.
    func getReadRelays(for pubkey: Pubkey) -> [RelayURL]? {
        guard let list = getCachedList(for: pubkey) else { return nil }
        return list.relays.values
            .filter { $0.rwConfiguration.canRead }
            .map { $0.url }
    }

    /// Returns the full cached `NIP65.RelayList` for the given author, or `nil` if not yet fetched.
    ///
    /// Accessing a cached entry promotes it to the most-recently-used position.
    func getCachedList(for pubkey: Pubkey) -> NIP65.RelayList? {
        guard let index = cache.firstIndex(where: { $0.key == pubkey }) else { return nil }
        let entry = cache.remove(at: index)
        cache.append(entry)
        return entry.value
    }

    /// Stores a relay list for the given author, evicting the least-recently-used entry if at capacity.
    func store(pubkey: Pubkey, relayList: NIP65.RelayList) {
        // Remove existing entry if present (will be re-appended at the end)
        cache.removeAll(where: { $0.key == pubkey })
        cache.append((key: pubkey, value: relayList))
        evictIfNeeded()
    }

    /// Stores an empty relay list to record that we attempted a fetch and found nothing.
    func storeEmpty(pubkey: Pubkey) {
        store(pubkey: pubkey, relayList: NIP65.RelayList())
    }

    /// Returns `true` if the pubkey has a cached entry (even if the relay list is empty).
    func hasCachedEntry(for pubkey: Pubkey) -> Bool {
        return cache.contains(where: { $0.key == pubkey })
    }

    /// Fetches the kind-10002 relay list for `pubkey` if not already cached or in-flight.
    ///
    /// The fetch is performed via `SubscriptionManager.streamExistingEvents` with a short timeout.
    /// Results are cached; an empty list is stored when no event is found.
    ///
    /// - Parameters:
    ///   - pubkey: The author whose relay list to fetch.
    ///   - reader: The subscription manager to use for the network request.
    func fetchIfNeeded(pubkey: Pubkey, using reader: NostrNetworkManager.SubscriptionManager) async {
        guard !hasCachedEntry(for: pubkey) else { return }
        guard !inFlight.contains(pubkey) else { return }

        inFlight.insert(pubkey)
        defer { inFlight.remove(pubkey) }

        let filter = NostrFilter(kinds: [.relay_list], limit: 1, authors: [pubkey])
        var bestEvent: NostrEvent? = nil

        for await lender in reader.streamExistingEvents(filters: [filter], timeout: .seconds(4)) {
            lender.justUseACopy { event in
                guard event.known_kind == .relay_list else { return }
                guard event.pubkey == pubkey else { return }
                if let current = bestEvent {
                    if event.created_at > current.created_at {
                        bestEvent = event
                    }
                } else {
                    bestEvent = event
                }
            }
        }

        if let event = bestEvent, let relayList = try? NIP65.RelayList(event: event) {
            store(pubkey: pubkey, relayList: relayList)
        } else {
            storeEmpty(pubkey: pubkey)
        }
    }

    /// Batch-fetches kind-10002 relay lists for multiple pubkeys that are not already cached.
    ///
    /// Pubkeys are chunked into groups of up to 50 to avoid oversized filters.
    ///
    /// - Parameters:
    ///   - pubkeys: The authors whose relay lists to fetch.
    ///   - reader: The subscription manager to use for the network requests.
    func prefetch(pubkeys: [Pubkey], using reader: NostrNetworkManager.SubscriptionManager) async {
        let uncached = pubkeys.filter { !hasCachedEntry(for: $0) && !inFlight.contains($0) }
        guard !uncached.isEmpty else { return }

        // Mark all as in-flight
        for pk in uncached { inFlight.insert(pk) }
        defer { for pk in uncached { inFlight.remove(pk) } }

        let chunks = stride(from: 0, to: uncached.count, by: 50).map {
            Array(uncached[$0..<min($0 + 50, uncached.count)])
        }

        for chunk in chunks {
            let filter = NostrFilter(kinds: [.relay_list], limit: UInt32(chunk.count), authors: chunk)
            let chunkSet = Set(chunk)

            // Collect the best (newest) event per pubkey from the stream
            var bestEvents: [Pubkey: NostrEvent] = [:]

            for await lender in reader.streamExistingEvents(filters: [filter], timeout: .seconds(6)) {
                lender.justUseACopy { event in
                    guard event.known_kind == .relay_list else { return }
                    let pk = event.pubkey
                    guard chunkSet.contains(pk) else { return }
                    if let existing = bestEvents[pk] {
                        guard event.created_at > existing.created_at else { return }
                    }
                    bestEvents[pk] = event
                }
            }

            // Store parsed relay lists into the cache
            for (pk, event) in bestEvents {
                if let relayList = try? NIP65.RelayList(event: event) {
                    store(pubkey: pk, relayList: relayList)
                } else {
                    storeEmpty(pubkey: pk)
                }
            }

            // Store empty entries for pubkeys we didn't find at all
            for pk in chunk where !bestEvents.keys.contains(pk) && !hasCachedEntry(for: pk) {
                storeEmpty(pubkey: pk)
            }
        }
    }

    /// Removes all cached entries. Useful on logout or account switch.
    func clear() {
        cache.removeAll()
        inFlight.removeAll()
    }

    /// The current number of cached entries (for testing/debugging).
    var count: Int { cache.count }

    // MARK: - Private

    /// Evicts the least-recently-used entries until the cache is within capacity.
    private func evictIfNeeded() {
        while cache.count > maxEntries {
            cache.removeFirst()
        }
    }
}
