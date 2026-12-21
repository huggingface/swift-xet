# Xet

A Swift implementation of the
[Xet protocol](https://github.com/huggingface/xet-core)
for downloading files from Hugging Face's content-addressable storage (CAS).

Xet is a storage layer that provides efficient file transfer
through content-defined chunking, deduplication, and compression.
This package implements the download path,
enabling Swift applications to fetch files from Hugging Face Hub repositories
that use Xet storage.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Assets/xet-speed-dark.gif">
  <source media="(prefers-color-scheme: light)" srcset="Assets/xet-speed.gif">
  <img alt="XET vs LFS">
</picture>

## Requirements

- Swift 6.1+ / Xcode 16.3+
- macOS 13+ / iOS 15+ / tvOS 15+ / watchOS 8+ / visionOS / Linux

## Installation

### Swift Package Manager

Add the following to your `Package.swift` file:

```swift
dependencies: [
    .package(url: "https://github.com/huggingface/swift-xet.git", from: "1.0.0")
]
```

Then add the dependency to your target:

```swift
.target(
    name: "YourTarget",
    dependencies: [
        .product(name: "Xet", package: "swift-xet")
    ]
)
```

## Usage

### Downloading a File

To download a file, you need:

- A **file ID**: the 64-character hex hash from the `X-Xet-Hash` response header
- A **refresh URL**: the Hub endpoint for obtaining CAS access tokens

```swift
import Xet

try await Xet.withDownloader(
    refreshURL: refreshURL,
    hubToken: "hf_..."  // optional, required for private repos
) { downloader in
    // Download to memory
    let data = try await downloader.data(for: fileID)

    // Download to disk
    try await downloader.download(fileID, to: destinationURL)
}
```

### Download Progress

Both download methods accept an optional `progress` callback:

```swift
import Foundation

let progress = Progress(totalUnitCount: 0)
try await downloader.download(fileID, to: destinationURL) { completed, total in
    progress.totalUnitCount = total
    progress.completedUnitCount = completed
}
```

The counts measure reconstructed output bytes.
For partial downloads, they include only the requested output.
Chunk reuse counts each output position once.
Each call starts a new count, including retries by the caller.

Updates occur at most once every 100 milliseconds.
The first intermediate update and the final update bypass this interval.
Short downloads may report only completion.
The callback must return promptly;
it does not run on a specific actor or queue.
Calls are serial within each download and counts never decrease.

Disk downloads write each chunk at its final offset as it decodes,
so updates arrive as bytes reach the file
and memory use is bounded by network buffers rather than file size.
In-memory downloads append whole reconstruction terms in order
and report after each one,
so a file reconstructed from one term reports only completion.

A successful download reports equal completed and total counts,
including `(0, 0)` for empty output.
Disk downloads write to a temporary file in the destination directory.
The downloader validates and closes the temporary file,
then atomically renames it to the destination and reports completion.
Failed or canceled downloads do not report completion.
No callbacks occur after the method returns or throws.

### Partial Downloads

Both methods support partial downloads via the `byteRange` parameter:

```swift
// Download first 1MiB only
let data = try await downloader.data(
    for: fileID,
    byteRange: 0..<(1024 * 1024)
)
```

The file ID comes from the `X-Xet-Hash` header
when resolving a file URL without following redirects:

```swift
// Construct URLs for a Hugging Face repository
let repoType = "datasets"  // or "models", "spaces"
let repoID = "username/repo-name"
let revision = "main"
let filePath = "path/to/file.bin"

let resolveURL = URL(string:
    "https://huggingface.co/\(repoType)/\(repoID)/resolve/\(revision)/\(filePath)"
)!

let refreshURL = URL(string:
    "https://huggingface.co/api/\(repoType)/\(repoID)/xet-read-token/\(revision)"
)!

// Get the file ID by making a request that doesn't follow redirects
// and reading the X-Xet-Hash header from the response
```

### Tuning HTTP Performance

This package uses `AsyncHTTPClient` under the hood for CAS and xorb downloads.
The downloader manages a small pool of HTTP clients and shuts them down
automatically when you use `Xet.withDownloader`.
Tuning can help when you need to balance throughput, memory, and connection
limits for your network environment.

You can configure the client pool and timeouts through
`XetDownloader.Configuration`:

```swift
var configuration = XetDownloader.Configuration.default
configuration.connectionsPerHost = 8
configuration.poolSize = 2
configuration.readTimeout = 300

try await Xet.withDownloader(
    refreshURL: refreshURL,
    hubToken: "hf_...",
    configuration: configuration
) { downloader in
    try await downloader.download(fileID, to: destinationURL)
}
```

### Retries

The downloader retries a request that fails with a network error
or with HTTP status 408, 429, or 5xx other than 501.
By default, it makes up to 5 retries,
each after a random wait of up to 3, 9, 27, 81, and 243 seconds.
If a xorb download fails partway through,
the retry skips the chunks it already received.
A xorb download refused with HTTP 403 is made again
with a fresh presigned URL from a new reconstruction.

Use `maxRetries` and `retryBaseDelay` to change this behavior:

```swift
var configuration = XetDownloader.Configuration.default
configuration.maxRetries = 2
configuration.retryBaseDelay = 1
```


## How It Works

The Xet protocol reconstructs files from deduplicated, compressed chunks:

1. **Token Refresh**: Obtain a short-lived CAS access token from the Hub
2. **Reconstruction Query**: Fetch metadata describing which chunks comprise the file
3. **Chunk Download**: Fetch compressed chunk data from xorb storage
4. **Decompression**: Decompress chunks using LZ4 or BG4+LZ4
5. **Reassembly**: Concatenate chunks in order to reconstruct the file

### Xorb Format

Files are stored as _xorbs_ (Xet Orbs)—sequences of compressed chunks.
Each chunk has an 8-byte header specifying:

- Version (1 byte)
- Compressed size (3 bytes, little-endian)
- Compression scheme (1 byte): none, LZ4, or BG4+LZ4
- Uncompressed size (3 bytes, little-endian)

BG4 (Byte Grouping 4) is a preprocessing step that improves compression
for floating-point and structured data by grouping bytes by position.

## Alternatives Considered

We initially tried bridging
[xet-core](https://github.com/huggingface/xet-core) Rust code
into Swift through FFI using [UniFFI](https://mozilla.github.io/uniffi-rs/).
This approach was heavy and cumbersome,
and the indirection made it difficult to tune the HTTP stack.
We had better luck porting the code into Swift directly.

## Contributing

This is a community project and we welcome contributions.
Please check out
[Issues tagged with `good first issue`][good-first-issues]
if you are looking for a place to start!

Please ensure your code passes the build and test suite
before submitting a pull request.
You can run the tests with `swift test`.

[good-first-issues]: https://github.com/huggingface/swift-xet/issues?q=is%3Aissue%20state%3Aopen%20label%3A%22good%20first%20issue%22

## License

[Apache 2](LICENSE).
