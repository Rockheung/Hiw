import Foundation
import NetFS

/// Finder 가 해석하는 URI/경로 → 로컬 파일 URL. 원격(smb/afp/nfs/webdav/ftp)은 NetFS 로 마운트(Finder 창 없이).
enum URIResolver {
    static func resolve(_ input: String) async throws -> URL {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("/") || s.hasPrefix("~") {
            return URL(fileURLWithPath: (s as NSString).expandingTildeInPath)
        }
        guard let u = URL(string: s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.union(CharacterSet(charactersIn: "%"))) ?? s),
              let scheme = u.scheme?.lowercased() else {
            return URL(fileURLWithPath: (s as NSString).expandingTildeInPath)
        }
        if scheme == "file" { return URL(fileURLWithPath: u.path) }
        guard ["smb", "afp", "nfs", "ftp", "http", "https", "webdav"].contains(scheme) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return try await Task.detached { () -> URL in
            // 공유 루트만 마운트하고, URL 의 하위 경로는 마운트 지점 뒤에 붙인다.
            let parts = u.path.split(separator: "/", omittingEmptySubsequences: true)
            var shareURL = URLComponents(url: u, resolvingAgainstBaseURL: false)!
            shareURL.path = parts.first.map { "/" + $0 } ?? ""
            var mounts: Unmanaged<CFArray>?
            let rc = NetFSMountURLSync(shareURL.url! as CFURL, nil, nil, nil, nil, nil, &mounts)
            guard rc == 0 || rc == Int32(EEXIST), let arr = mounts?.takeRetainedValue() as? [String], let mp = arr.first else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "마운트 실패 (\(rc))"])
            }
            return parts.dropFirst().reduce(URL(fileURLWithPath: mp)) { $0.appendingPathComponent(String($1)) }
        }.value
    }
}
