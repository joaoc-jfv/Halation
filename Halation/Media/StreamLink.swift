import Foundation

/// A video on the web that another app hands over: Stremio's "M3U Playlist" external player saves a playlist holding one address,
/// and a `halation://` link carries one directly. Only http and https addresses are taken.
struct StreamLink: Equatable, Sendable {
    static let scheme = "halation"
    /// A playlist that hands over one stream is a few hundred bytes; nothing bigger is read.
    static let maximumPlaylistSize = 64 * 1024

    var url: URL
    /// What the sender calls the video, if it says.
    var title: String?

    init?(address: String, title: String? = nil) {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), Self.isWebAddress(url) else { return nil }
        self.url = url
        self.title = title.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// `halation://x-callback-url/play?url=<address>&filename=<name>`, the shape Infuse and others use.
    init?(link: URL) {
        guard link.scheme?.lowercased() == Self.scheme, link.host()?.lowercased() == "x-callback-url", link.path() == "/play",
              let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems,
              let address = items.first(where: { $0.name == "url" })?.value
        else { return nil }
        let name = items.first { $0.name == "filename" }?.value
        self.init(address: address, title: name.map(Self.withoutVideoExtension))
    }

    /// The first web address in an M3U playlist, with its `#EXTINF` title. Nil for an HLS manifest (its addresses are pieces of a
    /// video) and for a playlist of local files, which the sandbox couldn't open anyway.
    init?(playlist text: String) {
        guard !text.contains("#EXT-X-") else { return nil }
        var title: String?
        for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
            if line.hasPrefix("#EXTINF:") {
                title = line.firstIndex(of: ",").map { String(line[line.index(after: $0)...]) }
            } else if !line.hasPrefix("#") {
                if let link = StreamLink(address: line, title: title) { self = link; return }
                title = nil
            }
        }
        return nil
    }

    init?(playlistFile file: URL) {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Self.maximumPlaylistSize) else { return nil }
        self.init(playlist: String(decoding: data, as: UTF8.self))
    }

    /// What to call the stream when neither the sender nor the video says: the file name in the address, if it looks like one.
    /// Stremio's own addresses end in a number.
    var fallbackTitle: String {
        if let title { return title }
        let name = url.lastPathComponent
        let bare = Self.withoutVideoExtension(name)
        return bare != name && !bare.isEmpty ? bare : "Stream"
    }

    static func isPlaylist(_ url: URL) -> Bool { url.isFileURL && url.pathExtension.lowercased() == "m3u" }

    static func isWebAddress(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased()) && url.host()?.isEmpty == false
    }

    private static func withoutVideoExtension(_ name: String) -> String {
        let value = name as NSString
        return FolderPlaylist.videoExtensions.contains(value.pathExtension.lowercased()) ? value.deletingPathExtension : name
    }
}

extension URL {
    /// How libavformat and libmpv are told what to open: a path for a file, the address for a stream.
    var mediaPath: String { isFileURL ? path : absoluteString }
}
