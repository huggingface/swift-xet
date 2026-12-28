import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

extension URLRequest {
    /// Keeps this request and its response, which contain secrets, out of the session's URL cache.
    ///
    /// A URL cache stores a request's headers together with the response,
    /// in a file as plain text.
    /// The `no-store` directive alone doesn't prevent this:
    /// when the cache already has a response for the URL,
    /// `URLSession` stores it again with the headers of the request that it answers.
    /// So the request must not use a stored response either.
    mutating func keepOutOfURLCache() {
        setValue("no-store", forHTTPHeaderField: "Cache-Control")
        cachePolicy = .reloadIgnoringLocalCacheData
    }
}
