import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - 100% Native Swift CalDAV (RFC 4791), CardDAV (RFC 6352), Web Calendar/Contacts API & Apple .mobileconfig

extension WebSuiteAPI {

    // MARK: - Schema Initialization (SQLite zigvee.db)

    func initializeDAVSchemaLocked() throws {
        try execLocked("""
        CREATE TABLE IF NOT EXISTS dav_calendars (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id INTEGER NOT NULL,
            slug TEXT NOT NULL,
            display_name TEXT NOT NULL,
            description TEXT NOT NULL DEFAULT '',
            color TEXT NOT NULL DEFAULT '#3b82f6',
            components TEXT NOT NULL DEFAULT 'VEVENT,VTODO',
            ctag TEXT NOT NULL DEFAULT '',
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            UNIQUE(user_id, slug COLLATE NOCASE),
            FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS dav_calendar_items (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            calendar_id INTEGER NOT NULL,
            uid TEXT NOT NULL,
            component_type TEXT NOT NULL DEFAULT 'VEVENT',
            summary TEXT NOT NULL DEFAULT '',
            dtstart TEXT NOT NULL DEFAULT '',
            dtend TEXT NOT NULL DEFAULT '',
            location TEXT NOT NULL DEFAULT '',
            description TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL DEFAULT '',
            ics_data TEXT NOT NULL,
            etag TEXT NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            UNIQUE(calendar_id, uid),
            FOREIGN KEY (calendar_id) REFERENCES dav_calendars(id) ON DELETE CASCADE
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS dav_addressbooks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id INTEGER NOT NULL,
            slug TEXT NOT NULL,
            display_name TEXT NOT NULL,
            description TEXT NOT NULL DEFAULT '',
            ctag TEXT NOT NULL DEFAULT '',
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            UNIQUE(user_id, slug COLLATE NOCASE),
            FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS dav_contacts (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            addressbook_id INTEGER NOT NULL,
            uid TEXT NOT NULL,
            full_name TEXT NOT NULL DEFAULT '',
            email TEXT NOT NULL DEFAULT '',
            phone TEXT NOT NULL DEFAULT '',
            org TEXT NOT NULL DEFAULT '',
            vcard_data TEXT NOT NULL,
            etag TEXT NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            UNIQUE(addressbook_id, uid),
            FOREIGN KEY (addressbook_id) REFERENCES dav_addressbooks(id) ON DELETE CASCADE
        );
        """)
        try execLocked("CREATE INDEX IF NOT EXISTS idx_dav_cal_items_cal ON dav_calendar_items(calendar_id, dtstart);")
        try execLocked("CREATE INDEX IF NOT EXISTS idx_dav_contacts_book ON dav_contacts(addressbook_id, full_name);")
    }

    // MARK: - Default Collections Seeding

    func ensureDefaultCalendar(userId: Int64) -> SQLRow? {
        if queryRow("SELECT id FROM dav_calendars WHERE user_id = ? AND slug = 'personal' COLLATE NOCASE LIMIT 1", [.int(userId)]) == nil {
            _ = try? runSQL("""
                INSERT OR IGNORE INTO dav_calendars (user_id, slug, display_name, description, color, components, ctag)
                VALUES (?, 'personal', 'Personal', 'Zigvee Calendar', '#3b82f6', 'VEVENT', ?)
                """, [.int(userId), .text(newDAVToken())])
        }
        if queryRow("SELECT id FROM dav_calendars WHERE user_id = ? AND slug = 'reminders' COLLATE NOCASE LIMIT 1", [.int(userId)]) == nil {
            _ = try? runSQL("""
                INSERT OR IGNORE INTO dav_calendars (user_id, slug, display_name, description, color, components, ctag)
                VALUES (?, 'reminders', 'Reminders', 'Zigvee Reminders', '#f59e0b', 'VTODO', ?)
                """, [.int(userId), .text(newDAVToken())])
        }
        return queryRow("SELECT * FROM dav_calendars WHERE user_id = ? ORDER BY id ASC LIMIT 1", [.int(userId)])
    }

    func ensureDefaultAddressBook(userId: Int64) -> SQLRow? {
        if let existing = queryRow("SELECT * FROM dav_addressbooks WHERE user_id = ? ORDER BY id ASC LIMIT 1", [.int(userId)]) {
            return existing
        }
        let ctag = newDAVToken()
        _ = try? runSQL("""
            INSERT OR IGNORE INTO dav_addressbooks (user_id, slug, display_name, description, ctag)
            VALUES (?, 'contacts', 'Contacts', 'Zigvee Contacts', ?)
            """, [.int(userId), .text(ctag)])
        return queryRow("SELECT * FROM dav_addressbooks WHERE user_id = ? ORDER BY id ASC LIMIT 1", [.int(userId)])
    }

    private func newDAVToken() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private func computeETag(_ content: String) -> String {
        String(ZigveeCrypto.toHex(ZigveeCrypto.sha256(Array(content.utf8))).prefix(32))
    }

    // MARK: - Top-Level CalDAV / CardDAV Dispatcher

    /// Returns `true` if the request is a `.well-known/caldav`, `.well-known/carddav`, `/caldav`, `/carddav`, `/dav`,
    /// or root DAV (`PROPFIND`/`OPTIONS` on `/`) request and has been handled.
    func handleDAVRequest(_ req: BuiltInWebServer.ParsedHTTPRequest, fd: Int32, server: BuiltInWebServer, pathOnly: String) -> Bool {
        let method = req.method
        let davMethods: Set<String> = ["OPTIONS", "PROPFIND", "PROPPATCH", "REPORT", "MKCOL", "MKCALENDAR"]

        // 1. RFC 6764 well-known discovery redirects (used automatically by Apple Calendar, Reminders & Contacts)
        if pathOnly == "/.well-known/caldav" {
            server.sendResponse(
                fd: fd, status: 301, reason: "Moved Permanently",
                contentType: "text/plain; charset=utf-8",
                extraHeaders: ["Location": "/caldav/", "DAV": davHeaderValue],
                body: Data(), headOnly: method == "HEAD"
            )
            return true
        }
        if pathOnly == "/.well-known/carddav" {
            server.sendResponse(
                fd: fd, status: 301, reason: "Moved Permanently",
                contentType: "text/plain; charset=utf-8",
                extraHeaders: ["Location": "/carddav/", "DAV": davHeaderValue],
                body: Data(), headOnly: method == "HEAD"
            )
            return true
        }

        let isDAVPath = pathOnly == "/caldav" || pathOnly.hasPrefix("/caldav/")
            || pathOnly == "/carddav" || pathOnly.hasPrefix("/carddav/")
            || pathOnly == "/dav" || pathOnly.hasPrefix("/dav/")
            || pathOnly == "/principals" || pathOnly.hasPrefix("/principals/")
            || (pathOnly == "/" && davMethods.contains(method))

        guard isDAVPath else { return false }

        // 2. Authenticate via HTTP Basic Auth (or existing browser session cookie)
        guard let user = authenticateDAVUser(req) else {
            server.sendResponse(
                fd: fd, status: 401, reason: "Unauthorized",
                contentType: "text/plain; charset=utf-8",
                extraHeaders: [
                    "WWW-Authenticate": "Basic realm=\"Zigvee DAV\"",
                    "DAV": davHeaderValue,
                    "Cache-Control": "no-store"
                ],
                body: Data("Authentication required.\n".utf8),
                headOnly: method == "HEAD"
            )
            return true
        }

        if method == "OPTIONS" {
            server.sendResponse(
                fd: fd, status: 200, reason: "OK",
                contentType: "text/plain; charset=utf-8",
                extraHeaders: [
                    "DAV": davHeaderValue,
                    "Allow": "OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, PROPPATCH, REPORT, MKCOL, MKCALENDAR",
                    "MS-Author-Via": "DAV"
                ],
                body: Data(), headOnly: false
            )
            return true
        }

        let decodedPath = pathOnly.removingPercentEncoding ?? pathOnly
        let segs = decodedPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let depth = (req.headers["depth"] ?? "1").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 3. Root discovery: /, /dav, /caldav, /carddav, /principals
        if segs.isEmpty || (segs.count == 1 && ["dav", "caldav", "carddav", "principals"].contains(segs[0].lowercased())) {
            let href = segs.isEmpty ? "/" : "/\(segs[0].lowercased())/"
            sendDAVDiscoveryRoot(fd: fd, server: server, href: href, user: user)
            return true
        }

        // 4. Principal resource: /dav/principals/<user>/ or /principals/<user>/
        if (segs.count >= 3 && segs[0].lowercased() == "dav" && segs[1].lowercased() == "principals")
            || (segs.count >= 2 && segs[0].lowercased() == "principals") {
            let reqUser = segs[0].lowercased() == "dav" ? segs[2] : segs[1]
            guard reqUser.lowercased() == user.username.lowercased() else {
                sendDAVError(fd: fd, server: server, status: 403, reason: "Forbidden", message: "Access denied.")
                return true
            }
            sendDAVPrincipal(fd: fd, server: server, user: user)
            return true
        }

        // 5. CalDAV subtree: /caldav/<user>/[<slug>/[<uid>.ics]]
        if segs[0].lowercased() == "caldav" {
            handleCalDAV(fd: fd, req: req, server: server, user: user, segs: segs, depth: depth)
            return true
        }

        // 6. CardDAV subtree: /carddav/<user>/[<slug>/[<uid>.vcf]]
        if segs[0].lowercased() == "carddav" {
            handleCardDAV(fd: fd, req: req, server: server, user: user, segs: segs, depth: depth)
            return true
        }

        sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "DAV resource not found.")
        return true
    }

    private var davHeaderValue: String {
        "1, 2, 3, calendar-access, addressbook"
    }

    private func authenticateDAVUser(_ req: BuiltInWebServer.ParsedHTTPRequest) -> SessionUser? {
        if let auth = req.headers["authorization"], auth.lowercased().hasPrefix("basic ") {
            let b64 = String(auth.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let decoded = Data(base64Encoded: b64),
               let pair = String(data: decoded, encoding: .utf8),
               let colon = pair.firstIndex(of: ":") {
                let rawUser = String(pair[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
                let pass = String(pair[pair.index(after: colon)...])
                let cleanUser = (rawUser.split(separator: "@").first.map(String.init) ?? rawUser).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanUser.isEmpty, !pass.isEmpty,
                   let row = queryRow("SELECT id, username, password_hash, role, status FROM users WHERE username = ? COLLATE NOCASE LIMIT 1", [.text(cleanUser)]),
                   row.string("status", default: "approved") == "approved",
                   ZigveeCrypto.verifyPassword(pass, storedHash: row.string("password_hash")) {
                    return SessionUser(userId: row.int64("id"), username: row.string("username"), role: row.string("role", default: "user"))
                }
            }
            return nil
        }
        return currentSession(req)
    }

    private func sendDAVXML(fd: Int32, server: BuiltInWebServer, status: Int = 207, reason: String = "Multi-Status", xml: String) {
        server.sendResponse(
            fd: fd,
            status: status,
            reason: reason,
            contentType: "application/xml; charset=utf-8",
            extraHeaders: ["DAV": davHeaderValue, "Cache-Control": "no-store"],
            body: Data(xml.utf8),
            headOnly: false
        )
    }

    private func sendDAVError(fd: Int32, server: BuiltInWebServer, status: Int, reason: String, message: String) {
        server.sendResponse(
            fd: fd, status: status, reason: reason,
            contentType: "text/plain; charset=utf-8",
            extraHeaders: ["DAV": davHeaderValue],
            body: Data((message + "\n").utf8),
            headOnly: false
        )
    }

    private func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func principalHref(for user: SessionUser) -> String {
        "/dav/principals/\(user.username)/"
    }

    private func sendDAVDiscoveryRoot(fd: Int32, server: BuiltInWebServer, href: String, user: SessionUser) {
        let pHref = principalHref(for: user)
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav" xmlns:CR="urn:ietf:params:xml:ns:carddav">
          <D:response>
            <D:href>\(xmlEscape(href))</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype><D:collection/></D:resourcetype>
                <D:current-user-principal><D:href>\(xmlEscape(pHref))</D:href></D:current-user-principal>
                <D:principal-URL><D:href>\(xmlEscape(pHref))</D:href></D:principal-URL>
                <C:calendar-home-set><D:href>/caldav/\(xmlEscape(user.username))/</D:href></C:calendar-home-set>
                <CR:addressbook-home-set><D:href>/carddav/\(xmlEscape(user.username))/</D:href></CR:addressbook-home-set>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """
        sendDAVXML(fd: fd, server: server, xml: xml)
    }

    private func sendDAVPrincipal(fd: Int32, server: BuiltInWebServer, user: SessionUser) {
        let pHref = principalHref(for: user)
        let emailAddr = "\(user.username)@\(mailDomain)"
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav" xmlns:CR="urn:ietf:params:xml:ns:carddav">
          <D:response>
            <D:href>\(xmlEscape(pHref))</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype><D:principal/></D:resourcetype>
                <D:displayname>\(xmlEscape(user.username))</D:displayname>
                <D:current-user-principal><D:href>\(xmlEscape(pHref))</D:href></D:current-user-principal>
                <D:principal-URL><D:href>\(xmlEscape(pHref))</D:href></D:principal-URL>
                <C:calendar-home-set><D:href>/caldav/\(xmlEscape(user.username))/</D:href></C:calendar-home-set>
                <C:calendar-user-address-set><D:href>mailto:\(xmlEscape(emailAddr))</D:href></C:calendar-user-address-set>
                <CR:addressbook-home-set><D:href>/carddav/\(xmlEscape(user.username))/</D:href></CR:addressbook-home-set>
                <D:supported-report-set>
                  <D:supported-report><D:report><D:expand-property/></D:report></D:supported-report>
                </D:supported-report-set>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """
        sendDAVXML(fd: fd, server: server, xml: xml)
    }

    // MARK: - CalDAV Handler (/caldav/<user>/[<slug>/[<uid>.ics]])

    private func handleCalDAV(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, user: SessionUser, segs: [String], depth: String) {
        guard segs.count >= 2, segs[1].lowercased() == user.username.lowercased() else {
            sendDAVError(fd: fd, server: server, status: 403, reason: "Forbidden", message: "Access denied.")
            return
        }
        _ = ensureDefaultCalendar(userId: user.userId)

        // Calendar home: /caldav/<user>/
        if segs.count == 2 {
            let homeHref = "/caldav/\(user.username)/"
            let emailAddr = "\(user.username)@\(mailDomain)"
            var responses: [String] = ["""
              <D:response>
                <D:href>\(xmlEscape(homeHref))</D:href>
                <D:propstat>
                  <D:prop>
                    <D:resourcetype><D:collection/></D:resourcetype>
                    <D:displayname>\(xmlEscape(user.username)) Calendars</D:displayname>
                    <D:current-user-principal><D:href>\(xmlEscape(principalHref(for: user)))</D:href></D:current-user-principal>
                    <D:principal-URL><D:href>\(xmlEscape(principalHref(for: user)))</D:href></D:principal-URL>
                    <C:calendar-home-set><D:href>\(xmlEscape(homeHref))</D:href></C:calendar-home-set>
                    <C:calendar-user-address-set><D:href>mailto:\(xmlEscape(emailAddr))</D:href></C:calendar-user-address-set>
                    <D:current-user-privilege-set>
                      <D:privilege><D:read/></D:privilege>
                      <D:privilege><D:write/></D:privilege>
                      <D:privilege><D:bind/></D:privilege>
                      <D:privilege><D:unbind/></D:privilege>
                      <D:privilege><D:all/></D:privilege>
                    </D:current-user-privilege-set>
                  </D:prop>
                  <D:status>HTTP/1.1 200 OK</D:status>
                </D:propstat>
              </D:response>
            """]
            if depth != "0" {
                let cals = queryRows("SELECT * FROM dav_calendars WHERE user_id = ? ORDER BY id ASC", [.int(user.userId)])
                for cal in cals {
                    responses.append(calendarCollectionResponseXML(user: user, cal: cal))
                }
            }
            sendDAVXML(fd: fd, server: server, xml: wrapMultistatus(responses))
            return
        }

        let rawSlugSegment = segs[2]
        let slug = sanitizeDAVSlug(stripICSExtension(rawSlugSegment))

        // Calendar collection: /caldav/<user>/<slug>/
        if segs.count == 3 {
            let bodyStr = String(decoding: req.body, as: UTF8.self)
            switch req.method {
            case "MKCALENDAR", "MKCOL":
                let name = extractXMLTagValue(bodyStr, localName: "displayname") ?? slug
                let color = extractXMLTagValue(bodyStr, localName: "calendar-color") ?? "#3b82f6"
                let desc = extractXMLTagValue(bodyStr, localName: "calendar-description") ?? ""
                let comps: String
                if bodyStr.uppercased().contains("VTODO") && !bodyStr.uppercased().contains("VEVENT") {
                    comps = "VTODO"
                } else if bodyStr.uppercased().contains("VEVENT") && !bodyStr.uppercased().contains("VTODO") {
                    comps = "VEVENT"
                } else {
                    comps = "VEVENT,VTODO"
                }
                do {
                    _ = try runSQL("""
                        INSERT INTO dav_calendars (user_id, slug, display_name, description, color, components, ctag)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """, [.int(user.userId), .text(slug), .text(name), .text(desc), .text(normalizeHexColor(color)), .text(comps), .text(newDAVToken())])
                    server.sendResponse(fd: fd, status: 201, reason: "Created", contentType: "text/plain", extraHeaders: ["DAV": davHeaderValue], body: Data(), headOnly: false)
                } catch {
                    sendDAVError(fd: fd, server: server, status: 405, reason: "Method Not Allowed", message: "Calendar already exists.")
                }
                return

            case "PROPPATCH":
                guard let cal = queryRow("SELECT * FROM dav_calendars WHERE user_id = ? AND slug = ? COLLATE NOCASE", [.int(user.userId), .text(slug)]) else {
                    sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Calendar not found."); return
                }
                let newName = extractXMLTagValue(bodyStr, localName: "displayname") ?? cal.string("display_name")
                let newColor = extractXMLTagValue(bodyStr, localName: "calendar-color").map { normalizeHexColor($0) } ?? cal.string("color")
                let newDesc = extractXMLTagValue(bodyStr, localName: "calendar-description") ?? cal.string("description")
                _ = try? runSQL("UPDATE dav_calendars SET display_name = ?, color = ?, description = ?, ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newName), .text(newColor), .text(newDesc), .text(newDAVToken()), .int(cal.int64("id"))])
                let xml = """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response>
                    <D:href>/caldav/\(xmlEscape(user.username))/\(xmlEscape(cal.string("slug")))/</D:href>
                    <D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
                  </D:response>
                </D:multistatus>
                """
                sendDAVXML(fd: fd, server: server, xml: xml)
                return

            case "DELETE":
                guard let cal = queryRow("SELECT id FROM dav_calendars WHERE user_id = ? AND slug = ? COLLATE NOCASE", [.int(user.userId), .text(slug)]) else {
                    sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Calendar not found."); return
                }
                _ = try? runSQL("DELETE FROM dav_calendars WHERE id = ?", [.int(cal.int64("id"))])
                server.sendResponse(fd: fd, status: 204, reason: "No Content", contentType: "text/plain", extraHeaders: ["DAV": davHeaderValue], body: Data(), headOnly: false)
                return

            case "PROPFIND":
                guard let cal = queryRow("SELECT * FROM dav_calendars WHERE user_id = ? AND slug = ? COLLATE NOCASE", [.int(user.userId), .text(slug)]) else {
                    sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Calendar not found."); return
                }
                var responses = [calendarCollectionResponseXML(user: user, cal: cal)]
                if depth != "0" {
                    let items = queryRows("SELECT uid, etag FROM dav_calendar_items WHERE calendar_id = ? ORDER BY id ASC", [.int(cal.int64("id"))])
                    for it in items {
                        let itemHref = "/caldav/\(user.username)/\(cal.string("slug"))/\(it.string("uid")).ics"
                        responses.append("""
                          <D:response>
                            <D:href>\(xmlEscape(itemHref))</D:href>
                            <D:propstat>
                              <D:prop>
                                <D:getetag>"\(xmlEscape(it.string("etag")))"</D:getetag>
                                <D:getcontenttype>text/calendar; charset=utf-8</D:getcontenttype>
                              </D:prop>
                              <D:status>HTTP/1.1 200 OK</D:status>
                            </D:propstat>
                          </D:response>
                        """)
                    }
                }
                sendDAVXML(fd: fd, server: server, xml: wrapMultistatus(responses))
                return

            case "REPORT":
                guard let cal = queryRow("SELECT * FROM dav_calendars WHERE user_id = ? AND slug = ? COLLATE NOCASE", [.int(user.userId), .text(slug)]) else {
                    sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Calendar not found."); return
                }
                let calId = cal.int64("id")
                let calSlug = cal.string("slug")
                let ctag = cal.string("ctag")
                let lowerBody = bodyStr.lowercased()
                let items: [SQLRow]
                if lowerBody.contains("calendar-multiget") {
                    let hrefs = extractAllXMLTagValues(bodyStr, localName: "href")
                    let wantedUIDs = Set(hrefs.map { stripICSExtension(URL(fileURLWithPath: $0).lastPathComponent) })
                    items = queryRows("SELECT * FROM dav_calendar_items WHERE calendar_id = ?", [.int(calId)])
                        .filter { wantedUIDs.contains($0.string("uid")) }
                } else if lowerBody.contains("vtodo") && !lowerBody.contains("vevent") {
                    items = queryRows("SELECT * FROM dav_calendar_items WHERE calendar_id = ? AND component_type = 'VTODO' ORDER BY id ASC", [.int(calId)])
                } else if lowerBody.contains("vevent") && !lowerBody.contains("vtodo") {
                    items = queryRows("SELECT * FROM dav_calendar_items WHERE calendar_id = ? AND component_type = 'VEVENT' ORDER BY id ASC", [.int(calId)])
                } else {
                    items = queryRows("SELECT * FROM dav_calendar_items WHERE calendar_id = ? ORDER BY id ASC", [.int(calId)])
                }
                let includeData = lowerBody.contains("calendar-data") || !lowerBody.contains("sync-collection")
                var responses: [String] = []
                for it in items {
                    let itemHref = "/caldav/\(user.username)/\(calSlug)/\(it.string("uid")).ics"
                    let dataTag = includeData ? "\n        <C:calendar-data>\(xmlEscape(it.string("ics_data")))</C:calendar-data>" : ""
                    responses.append("""
                      <D:response>
                        <D:href>\(xmlEscape(itemHref))</D:href>
                        <D:propstat>
                          <D:prop>
                            <D:getetag>"\(xmlEscape(it.string("etag")))"</D:getetag>
                            <D:getcontenttype>text/calendar; charset=utf-8</D:getcontenttype>\(dataTag)
                          </D:prop>
                          <D:status>HTTP/1.1 200 OK</D:status>
                        </D:propstat>
                      </D:response>
                    """)
                }
                let extra = lowerBody.contains("sync-collection") ? "\n  <D:sync-token>https://\(xmlEscape(mailDomain))/ns/sync/\(xmlEscape(ctag))</D:sync-token>" : ""
                sendDAVXML(fd: fd, server: server, xml: wrapMultistatus(responses, trailing: extra))
                return

            case "GET", "HEAD":
                guard let cal = queryRow("SELECT * FROM dav_calendars WHERE user_id = ? AND slug = ? COLLATE NOCASE", [.int(user.userId), .text(slug)]) else {
                    sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Calendar not found."); return
                }
                let items = queryRows("SELECT ics_data FROM dav_calendar_items WHERE calendar_id = ? ORDER BY dtstart ASC, id ASC", [.int(cal.int64("id"))])
                let combined = buildCombinedICS(calendarName: cal.string("display_name", default: "Zigvee Calendar"), items: items.map { $0.string("ics_data") })
                let etag = cal.string("ctag", default: computeETag(combined))
                server.sendResponse(
                    fd: fd, status: 200, reason: "OK",
                    contentType: "text/calendar; charset=utf-8",
                    extraHeaders: [
                        "ETag": "\"\(etag)\"",
                        "DAV": davHeaderValue,
                        "Content-Disposition": "inline; filename=\"\(cal.string("slug", default: "calendar")).ics\"",
                        "Cache-Control": "no-store"
                    ],
                    body: Data(combined.utf8),
                    headOnly: req.method == "HEAD"
                )
                return

            default:
                sendDAVError(fd: fd, server: server, status: 405, reason: "Method Not Allowed", message: "Unsupported method \(req.method).")
                return
            }
        }

        // Individual .ics resource: /caldav/<user>/<slug>/<uid>.ics
        guard let cal = queryRow("SELECT * FROM dav_calendars WHERE user_id = ? AND slug = ? COLLATE NOCASE", [.int(user.userId), .text(slug)]) else {
            sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Calendar not found."); return
        }
        let calId = cal.int64("id")
        let itemUID = stripICSExtension(segs[3])

        switch req.method {
        case "GET", "HEAD":
            guard let it = queryRow("SELECT ics_data, etag FROM dav_calendar_items WHERE calendar_id = ? AND uid = ?", [.int(calId), .text(itemUID)]) else {
                sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Calendar item not found."); return
            }
            server.sendResponse(
                fd: fd, status: 200, reason: "OK",
                contentType: "text/calendar; charset=utf-8",
                extraHeaders: ["ETag": "\"\(it.string("etag"))\"", "DAV": davHeaderValue, "Cache-Control": "no-store"],
                body: Data(it.string("ics_data").utf8),
                headOnly: req.method == "HEAD"
            )

        case "PUT":
            let icsRaw = String(decoding: req.body, as: UTF8.self)
            guard !icsRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                sendDAVError(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Empty iCalendar payload."); return
            }
            let meta = parseICSFields(icsRaw, fallbackUID: itemUID)
            let uid = itemUID.isEmpty ? meta.uid : itemUID
            let etag = computeETag(icsRaw)
            let existed = queryRow("SELECT id FROM dav_calendar_items WHERE calendar_id = ? AND uid = ?", [.int(calId), .text(uid)]) != nil
            if existed {
                _ = try? runSQL("""
                    UPDATE dav_calendar_items
                    SET component_type = ?, summary = ?, dtstart = ?, dtend = ?, location = ?, description = ?, status = ?, ics_data = ?, etag = ?, updated_at = CURRENT_TIMESTAMP
                    WHERE calendar_id = ? AND uid = ?
                    """, [.text(meta.componentType), .text(meta.summary), .text(meta.dtstart), .text(meta.dtend), .text(meta.location), .text(meta.description), .text(meta.status), .text(icsRaw), .text(etag), .int(calId), .text(uid)])
            } else {
                _ = try? runSQL("""
                    INSERT INTO dav_calendar_items (calendar_id, uid, component_type, summary, dtstart, dtend, location, description, status, ics_data, etag)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.int(calId), .text(uid), .text(meta.componentType), .text(meta.summary), .text(meta.dtstart), .text(meta.dtend), .text(meta.location), .text(meta.description), .text(meta.status), .text(icsRaw), .text(etag)])
            }
            _ = try? runSQL("UPDATE dav_calendars SET ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newDAVToken()), .int(calId)])
            server.sendResponse(
                fd: fd,
                status: existed ? 204 : 201,
                reason: existed ? "No Content" : "Created",
                contentType: "text/plain",
                extraHeaders: ["ETag": "\"\(etag)\"", "DAV": davHeaderValue],
                body: Data(), headOnly: false
            )

        case "DELETE":
            _ = try? runSQL("DELETE FROM dav_calendar_items WHERE calendar_id = ? AND uid = ?", [.int(calId), .text(itemUID)])
            _ = try? runSQL("UPDATE dav_calendars SET ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newDAVToken()), .int(calId)])
            server.sendResponse(fd: fd, status: 204, reason: "No Content", contentType: "text/plain", extraHeaders: ["DAV": davHeaderValue], body: Data(), headOnly: false)

        default:
            sendDAVError(fd: fd, server: server, status: 405, reason: "Method Not Allowed", message: "Unsupported method \(req.method).")
        }
    }

    private func calendarCollectionResponseXML(user: SessionUser, cal: SQLRow) -> String {
        let slug = cal.string("slug")
        let href = "/caldav/\(user.username)/\(slug)/"
        let ctag = cal.string("ctag")
        let color = cal.string("color", default: "#3b82f6")
        let appleColor = color.count == 7 ? "\(color)ff" : color
        let comps = cal.string("components", default: "VEVENT,VTODO")
            .split(separator: ",")
            .map { "<C:comp name=\"\(xmlEscape(String($0).trimmingCharacters(in: .whitespaces)))\"/>" }
            .joined()
        return """
          <D:response>
            <D:href>\(xmlEscape(href))</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype><D:collection/><C:calendar/></D:resourcetype>
                <D:displayname>\(xmlEscape(cal.string("display_name")))</D:displayname>
                <C:calendar-description>\(xmlEscape(cal.string("description")))</C:calendar-description>
                <A:calendar-color>\(xmlEscape(appleColor))</A:calendar-color>
                <CS:getctag>\(xmlEscape(ctag))</CS:getctag>
                <D:sync-token>https://\(xmlEscape(mailDomain))/ns/sync/\(xmlEscape(ctag))</D:sync-token>
                <C:supported-calendar-component-set>\(comps)</C:supported-calendar-component-set>
                <D:current-user-privilege-set>
                  <D:privilege><D:read/></D:privilege>
                  <D:privilege><D:write/></D:privilege>
                  <D:privilege><D:write-content/></D:privilege>
                  <D:privilege><D:bind/></D:privilege>
                  <D:privilege><D:unbind/></D:privilege>
                  <D:privilege><D:all/></D:privilege>
                </D:current-user-privilege-set>
                <D:supported-report-set>
                  <D:supported-report><D:report><C:calendar-query/></D:report></D:supported-report>
                  <D:supported-report><D:report><C:calendar-multiget/></D:report></D:supported-report>
                  <D:supported-report><D:report><D:sync-collection/></D:report></D:supported-report>
                </D:supported-report-set>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
        """
    }

    // MARK: - CardDAV Handler (/carddav/<user>/[<slug>/[<uid>.vcf]])

    private func handleCardDAV(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, user: SessionUser, segs: [String], depth: String) {
        guard segs.count >= 2, segs[1].lowercased() == user.username.lowercased() else {
            sendDAVError(fd: fd, server: server, status: 403, reason: "Forbidden", message: "Access denied.")
            return
        }
        _ = ensureDefaultAddressBook(userId: user.userId)

        // Addressbook home: /carddav/<user>/
        if segs.count == 2 {
            let homeHref = "/carddav/\(user.username)/"
            var responses: [String] = ["""
              <D:response>
                <D:href>\(xmlEscape(homeHref))</D:href>
                <D:propstat>
                  <D:prop>
                    <D:resourcetype><D:collection/></D:resourcetype>
                    <D:displayname>\(xmlEscape(user.username)) Contacts</D:displayname>
                    <D:current-user-principal><D:href>\(xmlEscape(principalHref(for: user)))</D:href></D:current-user-principal>
                    <D:principal-URL><D:href>\(xmlEscape(principalHref(for: user)))</D:href></D:principal-URL>
                    <CR:addressbook-home-set><D:href>\(xmlEscape(homeHref))</D:href></CR:addressbook-home-set>
                  </D:prop>
                  <D:status>HTTP/1.1 200 OK</D:status>
                </D:propstat>
              </D:response>
            """]
            if depth != "0" {
                let books = queryRows("SELECT * FROM dav_addressbooks WHERE user_id = ? ORDER BY id ASC", [.int(user.userId)])
                for book in books {
                    responses.append(addressBookCollectionResponseXML(user: user, book: book))
                }
            }
            sendDAVXML(fd: fd, server: server, xml: wrapMultistatus(responses))
            return
        }

        let slug = sanitizeDAVSlug(segs[2])

        // Addressbook collection: /carddav/<user>/<slug>/
        if segs.count == 3 {
            let bodyStr = String(decoding: req.body, as: UTF8.self)
            switch req.method {
            case "MKCOL":
                let name = extractXMLTagValue(bodyStr, localName: "displayname") ?? slug
                _ = try? runSQL("INSERT OR IGNORE INTO dav_addressbooks (user_id, slug, display_name, ctag) VALUES (?, ?, ?, ?)", [.int(user.userId), .text(slug), .text(name), .text(newDAVToken())])
                server.sendResponse(fd: fd, status: 201, reason: "Created", contentType: "text/plain", extraHeaders: ["DAV": davHeaderValue], body: Data(), headOnly: false)
                return

            case "PROPFIND":
                guard let book = queryRow("SELECT * FROM dav_addressbooks WHERE user_id = ? AND slug = ? COLLATE NOCASE", [.int(user.userId), .text(slug)]) else {
                    sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Address book not found."); return
                }
                var responses = [addressBookCollectionResponseXML(user: user, book: book)]
                if depth != "0" {
                    let contacts = queryRows("SELECT uid, etag FROM dav_contacts WHERE addressbook_id = ? ORDER BY id ASC", [.int(book.int64("id"))])
                    for ct in contacts {
                        let cHref = "/carddav/\(user.username)/\(book.string("slug"))/\(ct.string("uid")).vcf"
                        responses.append("""
                          <D:response>
                            <D:href>\(xmlEscape(cHref))</D:href>
                            <D:propstat>
                              <D:prop>
                                <D:getetag>"\(xmlEscape(ct.string("etag")))"</D:getetag>
                                <D:getcontenttype>text/vcard; charset=utf-8</D:getcontenttype>
                              </D:prop>
                              <D:status>HTTP/1.1 200 OK</D:status>
                            </D:propstat>
                          </D:response>
                        """)
                    }
                }
                sendDAVXML(fd: fd, server: server, xml: wrapMultistatus(responses))
                return

            case "REPORT":
                guard let book = queryRow("SELECT * FROM dav_addressbooks WHERE user_id = ? AND slug = ? COLLATE NOCASE", [.int(user.userId), .text(slug)]) else {
                    sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Address book not found."); return
                }
                let bookId = book.int64("id")
                let bookSlug = book.string("slug")
                let ctag = book.string("ctag")
                let lowerBody = bodyStr.lowercased()
                let contacts: [SQLRow]
                if lowerBody.contains("addressbook-multiget") {
                    let hrefs = extractAllXMLTagValues(bodyStr, localName: "href")
                    let wantedUIDs = Set(hrefs.map { stripVCFExtension(URL(fileURLWithPath: $0).lastPathComponent) })
                    contacts = queryRows("SELECT * FROM dav_contacts WHERE addressbook_id = ?", [.int(bookId)])
                        .filter { wantedUIDs.contains($0.string("uid")) }
                } else {
                    contacts = queryRows("SELECT * FROM dav_contacts WHERE addressbook_id = ? ORDER BY id ASC", [.int(bookId)])
                }
                let includeData = lowerBody.contains("address-data") || !lowerBody.contains("sync-collection")
                var responses: [String] = []
                for ct in contacts {
                    let cHref = "/carddav/\(user.username)/\(bookSlug)/\(ct.string("uid")).vcf"
                    let dataTag = includeData ? "\n        <CR:address-data>\(xmlEscape(ct.string("vcard_data")))</CR:address-data>" : ""
                    responses.append("""
                      <D:response>
                        <D:href>\(xmlEscape(cHref))</D:href>
                        <D:propstat>
                          <D:prop>
                            <D:getetag>"\(xmlEscape(ct.string("etag")))"</D:getetag>
                            <D:getcontenttype>text/vcard; charset=utf-8</D:getcontenttype>\(dataTag)
                          </D:prop>
                          <D:status>HTTP/1.1 200 OK</D:status>
                        </D:propstat>
                      </D:response>
                    """)
                }
                let extra = lowerBody.contains("sync-collection") ? "\n  <D:sync-token>https://\(xmlEscape(mailDomain))/ns/sync/\(xmlEscape(ctag))</D:sync-token>" : ""
                sendDAVXML(fd: fd, server: server, xml: wrapMultistatus(responses, trailing: extra))
                return

            case "GET", "HEAD":
                guard let cal = queryRow("SELECT * FROM dav_calendars WHERE user_id = ? AND slug = ? COLLATE NOCASE", [.int(user.userId), .text(slug)]) else {
                    sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Calendar not found."); return
                }
                let items = queryRows("SELECT ics_data FROM dav_calendar_items WHERE calendar_id = ? ORDER BY dtstart ASC, id ASC", [.int(cal.int64("id"))])
                let combined = buildCombinedICS(calendarName: cal.string("display_name", default: "Zigvee Calendar"), items: items.map { $0.string("ics_data") })
                let etag = cal.string("ctag", default: computeETag(combined))
                server.sendResponse(
                    fd: fd, status: 200, reason: "OK",
                    contentType: "text/calendar; charset=utf-8",
                    extraHeaders: [
                        "ETag": "\"\(etag)\"",
                        "DAV": davHeaderValue,
                        "Content-Disposition": "inline; filename=\"\(cal.string("slug", default: "calendar")).ics\"",
                        "Cache-Control": "no-store"
                    ],
                    body: Data(combined.utf8),
                    headOnly: req.method == "HEAD"
                )
                return

            default:
                sendDAVError(fd: fd, server: server, status: 405, reason: "Method Not Allowed", message: "Unsupported method \(req.method).")
                return
            }
        }

        // Individual .vcf contact: /carddav/<user>/<slug>/<uid>.vcf
        guard let book = queryRow("SELECT * FROM dav_addressbooks WHERE user_id = ? AND slug = ? COLLATE NOCASE", [.int(user.userId), .text(slug)]) else {
            sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Address book not found."); return
        }
        let bookId = book.int64("id")
        let contactUID = stripVCFExtension(segs[3])

        switch req.method {
        case "GET", "HEAD":
            guard let ct = queryRow("SELECT vcard_data, etag FROM dav_contacts WHERE addressbook_id = ? AND uid = ?", [.int(bookId), .text(contactUID)]) else {
                sendDAVError(fd: fd, server: server, status: 404, reason: "Not Found", message: "Contact not found."); return
            }
            server.sendResponse(
                fd: fd, status: 200, reason: "OK",
                contentType: "text/vcard; charset=utf-8",
                extraHeaders: ["ETag": "\"\(ct.string("etag"))\"", "DAV": davHeaderValue, "Cache-Control": "no-store"],
                body: Data(ct.string("vcard_data").utf8),
                headOnly: req.method == "HEAD"
            )

        case "PUT":
            let vcfRaw = String(decoding: req.body, as: UTF8.self)
            guard !vcfRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                sendDAVError(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Empty vCard payload."); return
            }
            let meta = parseVCardFields(vcfRaw, fallbackUID: contactUID)
            let uid = contactUID.isEmpty ? meta.uid : contactUID
            let etag = computeETag(vcfRaw)
            let existed = queryRow("SELECT id FROM dav_contacts WHERE addressbook_id = ? AND uid = ?", [.int(bookId), .text(uid)]) != nil
            if existed {
                _ = try? runSQL("""
                    UPDATE dav_contacts
                    SET full_name = ?, email = ?, phone = ?, org = ?, vcard_data = ?, etag = ?, updated_at = CURRENT_TIMESTAMP
                    WHERE addressbook_id = ? AND uid = ?
                    """, [.text(meta.fullName), .text(meta.email), .text(meta.phone), .text(meta.org), .text(vcfRaw), .text(etag), .int(bookId), .text(uid)])
            } else {
                _ = try? runSQL("""
                    INSERT INTO dav_contacts (addressbook_id, uid, full_name, email, phone, org, vcard_data, etag)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.int(bookId), .text(uid), .text(meta.fullName), .text(meta.email), .text(meta.phone), .text(meta.org), .text(vcfRaw), .text(etag)])
            }
            _ = try? runSQL("UPDATE dav_addressbooks SET ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newDAVToken()), .int(bookId)])
            server.sendResponse(
                fd: fd,
                status: existed ? 204 : 201,
                reason: existed ? "No Content" : "Created",
                contentType: "text/plain",
                extraHeaders: ["ETag": "\"\(etag)\"", "DAV": davHeaderValue],
                body: Data(), headOnly: false
            )

        case "DELETE":
            _ = try? runSQL("DELETE FROM dav_contacts WHERE addressbook_id = ? AND uid = ?", [.int(bookId), .text(contactUID)])
            _ = try? runSQL("UPDATE dav_addressbooks SET ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newDAVToken()), .int(bookId)])
            server.sendResponse(fd: fd, status: 204, reason: "No Content", contentType: "text/plain", extraHeaders: ["DAV": davHeaderValue], body: Data(), headOnly: false)

        default:
            sendDAVError(fd: fd, server: server, status: 405, reason: "Method Not Allowed", message: "Unsupported method \(req.method).")
        }
    }

    private func addressBookCollectionResponseXML(user: SessionUser, book: SQLRow) -> String {
        let slug = book.string("slug")
        let href = "/carddav/\(user.username)/\(slug)/"
        let ctag = book.string("ctag")
        return """
          <D:response>
            <D:href>\(xmlEscape(href))</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype><D:collection/><CR:addressbook/></D:resourcetype>
                <D:displayname>\(xmlEscape(book.string("display_name")))</D:displayname>
                <CR:addressbook-description>\(xmlEscape(book.string("description")))</CR:addressbook-description>
                <CS:getctag>\(xmlEscape(ctag))</CS:getctag>
                <D:sync-token>https://\(xmlEscape(mailDomain))/ns/sync/\(xmlEscape(ctag))</D:sync-token>
                <D:current-user-privilege-set>
                  <D:privilege><D:read/></D:privilege>
                  <D:privilege><D:write/></D:privilege>
                  <D:privilege><D:write-content/></D:privilege>
                  <D:privilege><D:bind/></D:privilege>
                  <D:privilege><D:unbind/></D:privilege>
                  <D:privilege><D:all/></D:privilege>
                </D:current-user-privilege-set>
                <D:supported-report-set>
                  <D:supported-report><D:report><CR:addressbook-query/></D:report></D:supported-report>
                  <D:supported-report><D:report><CR:addressbook-multiget/></D:report></D:supported-report>
                  <D:supported-report><D:report><D:sync-collection/></D:report></D:supported-report>
                </D:supported-report-set>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
        """
    }

    private func wrapMultistatus(_ responses: [String], trailing: String = "") -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav" xmlns:CR="urn:ietf:params:xml:ns:carddav" xmlns:CS="http://calendarserver.org/ns/" xmlns:A="http://apple.com/ns/ical/">
        \(responses.joined(separator: "\n"))\(trailing)
        </D:multistatus>
        """
    }

    // MARK: - Web Calendar & Contacts REST API (/api/calendar/*, /api/contacts/*, /api/apple/mobileconfig)

    func dispatchCalendarAPI(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, segs: [String]) -> Bool {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized")
            return true
        }
        _ = ensureDefaultCalendar(userId: sess.userId)
        let method = req.method

        if segs.count == 3 && segs[2] == "calendars" {
            if method == "GET" {
                let rows = queryRows("SELECT * FROM dav_calendars WHERE user_id = ? ORDER BY id ASC", [.int(sess.userId)])
                sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
                    "ok": true,
                    "principal_url": "https://\(mailDomain)/dav/principals/\(sess.username)/",
                    "caldav_url": "https://\(mailDomain)/caldav/\(sess.username)/",
                    "carddav_url": "https://\(mailDomain)/carddav/\(sess.username)/",
                    "ics_url": "https://\(mailDomain)/caldav/\(sess.username)/personal.ics",
                    "calendars": rows.map { serializeCalendar($0) }
                ])
                return true
            }
            if method == "POST" {
                let data = parseJSONOrForm(req)
                let name = ((data["name"] as? String) ?? (data["display_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else {
                    sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Calendar name is required."); return true
                }
                let slug = sanitizeDAVSlug(name)
                let color = normalizeHexColor((data["color"] as? String) ?? "#3b82f6")
                let desc = ((data["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                do {
                    let res = try runSQL("""
                        INSERT INTO dav_calendars (user_id, slug, display_name, description, color, components, ctag)
                        VALUES (?, ?, ?, ?, ?, 'VEVENT,VTODO', ?)
                        """, [.int(sess.userId), .text(slug), .text(name), .text(desc), .text(color), .text(newDAVToken())])
                    let created = queryRow("SELECT * FROM dav_calendars WHERE id = ?", [.int(res.lastRowId)])
                    sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
                        "ok": true,
                        "calendar": created.map { serializeCalendar($0) } ?? [:]
                    ])
                } catch {
                    sendErr(fd: fd, server: server, status: 409, reason: "Conflict", message: "A calendar with that name already exists.")
                }
                return true
            }
        }

        if segs.count == 4 && segs[2] == "calendars", let calId = Int64(segs[3]), method == "DELETE" {
            let total = queryRow("SELECT COUNT(*) AS cnt FROM dav_calendars WHERE user_id = ?", [.int(sess.userId)])?.int("cnt") ?? 0
            guard total > 1 else {
                sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Cannot delete your only calendar."); return true
            }
            _ = try? runSQL("DELETE FROM dav_calendars WHERE id = ? AND user_id = ?", [.int(calId), .int(sess.userId)])
            sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "deleted": true])
            return true
        }

        if segs.count == 3 && segs[2] == "events" {
            if method == "GET" {
                let rows = queryRows("""
                    SELECT i.*, c.display_name AS calendar_name, c.color AS calendar_color, c.slug AS calendar_slug
                    FROM dav_calendar_items i
                    JOIN dav_calendars c ON c.id = i.calendar_id
                    WHERE c.user_id = ?
                    ORDER BY i.dtstart ASC, i.id DESC
                    """, [.int(sess.userId)])
                let cals = queryRows("SELECT * FROM dav_calendars WHERE user_id = ? ORDER BY id ASC", [.int(sess.userId)])
                sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
                    "ok": true,
                    "principal_url": "https://\(mailDomain)/dav/principals/\(sess.username)/",
                    "caldav_url": "https://\(mailDomain)/caldav/\(sess.username)/",
                    "carddav_url": "https://\(mailDomain)/carddav/\(sess.username)/",
                    "ics_url": "https://\(mailDomain)/caldav/\(sess.username)/personal.ics",
                    "calendars": cals.map { serializeCalendar($0) },
                    "events": rows.map { serializeCalendarItem($0) }
                ])
                return true
            }
            if method == "POST" {
                let data = parseJSONOrForm(req)
                let summary = ((data["summary"] as? String) ?? (data["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !summary.isEmpty else {
                    sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Event title is required."); return true
                }
                let compType = ((data["component_type"] as? String) ?? "VEVENT").uppercased() == "VTODO" ? "VTODO" : "VEVENT"
                let dtstart = ((data["dtstart"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let dtend = ((data["dtend"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let location = ((data["location"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let desc = ((data["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let statusStr = ((data["status"] as? String) ?? (compType == "VTODO" ? "NEEDS-ACTION" : "CONFIRMED")).uppercased()

                let requestedCalId = (data["calendar_id"] as? Int64) ?? (data["calendar_id"] as? Int).map(Int64.init)
                    ?? (data["calendar_id"] as? String).flatMap(Int64.init)
                let calRow: SQLRow?
                if let rcid = requestedCalId {
                    calRow = queryRow("SELECT * FROM dav_calendars WHERE id = ? AND user_id = ?", [.int(rcid), .int(sess.userId)])
                } else if compType == "VTODO" {
                    calRow = queryRow("SELECT * FROM dav_calendars WHERE user_id = ? AND slug = 'reminders' COLLATE NOCASE LIMIT 1", [.int(sess.userId)])
                        ?? ensureDefaultCalendar(userId: sess.userId)
                } else {
                    calRow = ensureDefaultCalendar(userId: sess.userId)
                }
                guard let cal = calRow else {
                    sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Calendar not found."); return true
                }
                let uid = "\(UUID().uuidString.lowercased())@\(mailDomain)"
                let ics = buildICS(uid: uid, componentType: compType, summary: summary, dtstart: dtstart, dtend: dtend, location: location, description: desc, status: statusStr)
                let etag = computeETag(ics)
                guard let res = try? runSQL("""
                    INSERT INTO dav_calendar_items (calendar_id, uid, component_type, summary, dtstart, dtend, location, description, status, ics_data, etag)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.int(cal.int64("id")), .text(uid), .text(compType), .text(summary), .text(dtstart), .text(dtend), .text(location), .text(desc), .text(statusStr), .text(ics), .text(etag)]) else {
                    sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: "Failed to save event."); return true
                }
                _ = try? runSQL("UPDATE dav_calendars SET ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newDAVToken()), .int(cal.int64("id"))])
                let saved = queryRow("""
                    SELECT i.*, c.display_name AS calendar_name, c.color AS calendar_color, c.slug AS calendar_slug
                    FROM dav_calendar_items i JOIN dav_calendars c ON c.id = i.calendar_id
                    WHERE i.id = ?
                    """, [.int(res.lastRowId)])
                sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
                    "ok": true,
                    "event": saved.map { serializeCalendarItem($0) } ?? [:]
                ])
                return true
            }
        }

        if segs.count == 3 && segs[2] == "import-ics" && method == "POST" {
            let data = parseJSONOrForm(req)
            let icsRaw = ((data["ics"] as? String) ?? String(decoding: req.body, as: UTF8.self)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard icsRaw.contains("BEGIN:VCALENDAR") else {
                sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Invalid iCalendar (.ics) data."); return true
            }
            guard let cal = ensureDefaultCalendar(userId: sess.userId) else {
                sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: "No calendar available."); return true
            }
            let meta = parseICSFields(icsRaw, fallbackUID: "\(UUID().uuidString.lowercased())@\(mailDomain)")
            let etag = computeETag(icsRaw)
            let calId = cal.int64("id")
            if queryRow("SELECT id FROM dav_calendar_items WHERE calendar_id = ? AND uid = ?", [.int(calId), .text(meta.uid)]) != nil {
                _ = try? runSQL("""
                    UPDATE dav_calendar_items
                    SET component_type = ?, summary = ?, dtstart = ?, dtend = ?, location = ?, description = ?, status = ?, ics_data = ?, etag = ?, updated_at = CURRENT_TIMESTAMP
                    WHERE calendar_id = ? AND uid = ?
                    """, [.text(meta.componentType), .text(meta.summary), .text(meta.dtstart), .text(meta.dtend), .text(meta.location), .text(meta.description), .text(meta.status), .text(icsRaw), .text(etag), .int(calId), .text(meta.uid)])
            } else {
                _ = try? runSQL("""
                    INSERT INTO dav_calendar_items (calendar_id, uid, component_type, summary, dtstart, dtend, location, description, status, ics_data, etag)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.int(calId), .text(meta.uid), .text(meta.componentType), .text(meta.summary), .text(meta.dtstart), .text(meta.dtend), .text(meta.location), .text(meta.description), .text(meta.status), .text(icsRaw), .text(etag)])
            }
            _ = try? runSQL("UPDATE dav_calendars SET ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newDAVToken()), .int(calId)])
            sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: ["ok": true, "uid": meta.uid, "summary": meta.summary])
            return true
        }

        if segs.count == 4 && segs[2] == "events", let itemId = Int64(segs[3]) {
            guard let existing = queryRow("""
                SELECT i.*, c.user_id FROM dav_calendar_items i
                JOIN dav_calendars c ON c.id = i.calendar_id
                WHERE i.id = ? AND c.user_id = ?
                """, [.int(itemId), .int(sess.userId)]) else {
                sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Event not found."); return true
            }
            let calId = existing.int64("calendar_id")
            if method == "PATCH" {
                let data = parseJSONOrForm(req)
                let summary = (data["summary"] as? String) ?? existing.string("summary")
                let dtstart = (data["dtstart"] as? String) ?? existing.string("dtstart")
                let dtend = (data["dtend"] as? String) ?? existing.string("dtend")
                let location = (data["location"] as? String) ?? existing.string("location")
                let desc = (data["description"] as? String) ?? existing.string("description")
                let statusStr = ((data["status"] as? String) ?? existing.string("status")).uppercased()
                let compType = existing.string("component_type", default: "VEVENT")
                let ics = buildICS(uid: existing.string("uid"), componentType: compType, summary: summary, dtstart: dtstart, dtend: dtend, location: location, description: desc, status: statusStr)
                let etag = computeETag(ics)
                _ = try? runSQL("""
                    UPDATE dav_calendar_items
                    SET summary = ?, dtstart = ?, dtend = ?, location = ?, description = ?, status = ?, ics_data = ?, etag = ?, updated_at = CURRENT_TIMESTAMP
                    WHERE id = ?
                    """, [.text(summary), .text(dtstart), .text(dtend), .text(location), .text(desc), .text(statusStr), .text(ics), .text(etag), .int(itemId)])
                _ = try? runSQL("UPDATE dav_calendars SET ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newDAVToken()), .int(calId)])
                sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true])
                return true
            }
            if method == "DELETE" {
                _ = try? runSQL("DELETE FROM dav_calendar_items WHERE id = ?", [.int(itemId)])
                _ = try? runSQL("UPDATE dav_calendars SET ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newDAVToken()), .int(calId)])
                sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "deleted": true])
                return true
            }
        }

        return false
    }

    func dispatchContactsAPI(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, segs: [String]) -> Bool {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized")
            return true
        }
        guard let book = ensureDefaultAddressBook(userId: sess.userId) else {
            sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: "Address book unavailable."); return true
        }
        let bookId = book.int64("id")
        let method = req.method

        if segs.count == 2 {
            if method == "GET" {
                let rows = queryRows("SELECT * FROM dav_contacts WHERE addressbook_id = ? ORDER BY full_name COLLATE NOCASE ASC, id ASC", [.int(bookId)])
                sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
                    "ok": true,
                    "carddav_url": "https://\(mailDomain)/carddav/\(sess.username)/",
                    "contacts": rows.map { serializeContact($0) }
                ])
                return true
            }
            if method == "POST" {
                let data = parseJSONOrForm(req)
                let fullName = ((data["full_name"] as? String) ?? (data["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let email = ((data["email"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let phone = ((data["phone"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let org = ((data["org"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !fullName.isEmpty || !email.isEmpty else {
                    sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Contact name or email is required."); return true
                }
                let effName = fullName.isEmpty ? email : fullName
                let uid = UUID().uuidString.lowercased()
                let vcf = buildVCard(uid: uid, fullName: effName, email: email, phone: phone, org: org)
                let etag = computeETag(vcf)
                guard let res = try? runSQL("""
                    INSERT INTO dav_contacts (addressbook_id, uid, full_name, email, phone, org, vcard_data, etag)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.int(bookId), .text(uid), .text(effName), .text(email), .text(phone), .text(org), .text(vcf), .text(etag)]) else {
                    sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: "Failed to save contact."); return true
                }
                _ = try? runSQL("UPDATE dav_addressbooks SET ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newDAVToken()), .int(bookId)])
                let saved = queryRow("SELECT * FROM dav_contacts WHERE id = ?", [.int(res.lastRowId)])
                sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
                    "ok": true,
                    "contact": saved.map { serializeContact($0) } ?? [:]
                ])
                return true
            }
        }

        if segs.count == 3, let cid = Int64(segs[2]) {
            guard let existing = queryRow("""
                SELECT c.* FROM dav_contacts c
                JOIN dav_addressbooks b ON b.id = c.addressbook_id
                WHERE c.id = ? AND b.user_id = ?
                """, [.int(cid), .int(sess.userId)]) else {
                sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Contact not found."); return true
            }
            if method == "PATCH" {
                let data = parseJSONOrForm(req)
                let fullName = (data["full_name"] as? String) ?? existing.string("full_name")
                let email = (data["email"] as? String) ?? existing.string("email")
                let phone = (data["phone"] as? String) ?? existing.string("phone")
                let org = (data["org"] as? String) ?? existing.string("org")
                let vcf = buildVCard(uid: existing.string("uid"), fullName: fullName, email: email, phone: phone, org: org)
                let etag = computeETag(vcf)
                _ = try? runSQL("""
                    UPDATE dav_contacts SET full_name = ?, email = ?, phone = ?, org = ?, vcard_data = ?, etag = ?, updated_at = CURRENT_TIMESTAMP
                    WHERE id = ?
                    """, [.text(fullName), .text(email), .text(phone), .text(org), .text(vcf), .text(etag), .int(cid)])
                _ = try? runSQL("UPDATE dav_addressbooks SET ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newDAVToken()), .int(existing.int64("addressbook_id"))])
                sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true])
                return true
            }
            if method == "DELETE" {
                _ = try? runSQL("DELETE FROM dav_contacts WHERE id = ?", [.int(cid)])
                _ = try? runSQL("UPDATE dav_addressbooks SET ctag = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newDAVToken()), .int(existing.int64("addressbook_id"))])
                sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "deleted": true])
                return true
            }
        }
        return false
    }

    // MARK: - One-Tap Apple Configuration Profile (.mobileconfig for iPhone, iPad & Mac)

    func apiAppleMobileConfig(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        _ = ensureDefaultCalendar(userId: sess.userId)
        _ = ensureDefaultAddressBook(userId: sess.userId)
        let qp = parseQueryParams(req.target)
        let davOnly = (qp["scope"] ?? "").lowercased() == "dav"
        let email = "\(sess.username)@\(mailDomain)"
        let domain = mailDomain
        let principalURL = "https://\(domain)/dav/principals/\(sess.username)/"
        func stableUUID(_ seed: String) -> String {
            let h = ZigveeCrypto.toHex(ZigveeCrypto.sha256(Array(seed.utf8))).uppercased()
            let chars = Array(h)
            guard chars.count >= 32 else { return UUID().uuidString }
            return "\(String(chars[0..<8]))-\(String(chars[8..<12]))-4\(String(chars[13..<16]))-A\(String(chars[17..<20]))-\(String(chars[20..<32]))"
        }
        let rootUUID = stableUUID(davOnly ? "zigvee-dav-profile-\(email)" : "zigvee-profile-\(email)")
        let mailUUID = stableUUID("zigvee-mail-\(email)")
        let calUUID = stableUUID(davOnly ? "zigvee-dav-caldav-\(email)" : "zigvee-caldav-\(email)")
        let cardUUID = stableUUID(davOnly ? "zigvee-dav-carddav-\(email)" : "zigvee-carddav-\(email)")

        let mailPayload = """
                <dict>
                    <key>EmailAccountDescription</key>
                    <string>Zigvee Mail (\(xmlEscape(email)))</string>
                    <key>EmailAccountName</key>
                    <string>\(xmlEscape(sess.username))</string>
                    <key>EmailAccountType</key>
                    <string>EmailTypeIMAP</string>
                    <key>EmailAddress</key>
                    <string>\(xmlEscape(email))</string>
                    <key>IncomingMailServerAuthentication</key>
                    <string>EmailAuthPassword</string>
                    <key>IncomingMailServerHostName</key>
                    <string>\(xmlEscape(domain))</string>
                    <key>IncomingMailServerPortNumber</key>
                    <integer>993</integer>
                    <key>IncomingMailServerUseSSL</key>
                    <true/>
                    <key>IncomingMailServerUsername</key>
                    <string>\(xmlEscape(email))</string>
                    <key>OutgoingMailServerAuthentication</key>
                    <string>EmailAuthPassword</string>
                    <key>OutgoingMailServerHostName</key>
                    <string>\(xmlEscape(domain))</string>
                    <key>OutgoingMailServerPortNumber</key>
                    <integer>587</integer>
                    <key>OutgoingMailServerUseSSL</key>
                    <true/>
                    <key>OutgoingMailServerUsername</key>
                    <string>\(xmlEscape(email))</string>
                    <key>OutgoingPasswordSameAsIncomingPassword</key>
                    <true/>
                    <key>PayloadDescription</key>
                    <string>Configures Zigvee Mail and Apple Notes (IMAP/SMTP)</string>
                    <key>PayloadDisplayName</key>
                    <string>Zigvee Mail &amp; Notes</string>
                    <key>PayloadIdentifier</key>
                    <string>com.zigvee.profile.\(xmlEscape(sess.username)).mail</string>
                    <key>PayloadType</key>
                    <string>com.apple.mail.managed</string>
                    <key>PayloadUUID</key>
                    <string>\(mailUUID)</string>
                    <key>PayloadVersion</key>
                    <integer>1</integer>
                </dict>
        """
        let davPayloads = """
                <dict>
                    <key>CalDAVAccountDescription</key>
                    <string>Zigvee Calendar &amp; Reminders</string>
                    <key>CalDAVHostName</key>
                    <string>\(xmlEscape(domain))</string>
                    <key>CalDAVPort</key>
                    <integer>443</integer>
                    <key>CalDAVPrincipalURL</key>
                    <string>\(xmlEscape(principalURL))</string>
                    <key>CalDAVUseSSL</key>
                    <true/>
                    <key>CalDAVUsername</key>
                    <string>\(xmlEscape(email))</string>
                    <key>PayloadDescription</key>
                    <string>Configures Zigvee CalDAV Calendar and Reminders</string>
                    <key>PayloadDisplayName</key>
                    <string>Zigvee Calendar &amp; Reminders</string>
                    <key>PayloadIdentifier</key>
                    <string>com.zigvee.profile.\(xmlEscape(sess.username)).\(davOnly ? "dav." : "")caldav</string>
                    <key>PayloadType</key>
                    <string>com.apple.caldav.account</string>
                    <key>PayloadUUID</key>
                    <string>\(calUUID)</string>
                    <key>PayloadVersion</key>
                    <integer>1</integer>
                </dict>
                <dict>
                    <key>CardDAVAccountDescription</key>
                    <string>Zigvee Contacts</string>
                    <key>CardDAVHostName</key>
                    <string>\(xmlEscape(domain))</string>
                    <key>CardDAVPort</key>
                    <integer>443</integer>
                    <key>CardDAVPrincipalURL</key>
                    <string>\(xmlEscape(principalURL))</string>
                    <key>CardDAVUseSSL</key>
                    <true/>
                    <key>CardDAVUsername</key>
                    <string>\(xmlEscape(email))</string>
                    <key>PayloadDescription</key>
                    <string>Configures Zigvee CardDAV Contacts</string>
                    <key>PayloadDisplayName</key>
                    <string>Zigvee Contacts</string>
                    <key>PayloadIdentifier</key>
                    <string>com.zigvee.profile.\(xmlEscape(sess.username)).\(davOnly ? "dav." : "")carddav</string>
                    <key>PayloadType</key>
                    <string>com.apple.carddav.account</string>
                    <key>PayloadUUID</key>
                    <string>\(cardUUID)</string>
                    <key>PayloadVersion</key>
                    <integer>1</integer>
                </dict>
        """
        let payloadEntries = davOnly ? davPayloads : (mailPayload + "\n" + davPayloads)
        let profileDesc = davOnly
            ? "Adds Zigvee Calendar, Reminders, and Contacts (\(xmlEscape(email))) without duplicating Mail"
            : "One-tap setup for Zigvee Mail, Notes, Calendar, Reminders, and Contacts (\(xmlEscape(email)))"
        let profileName = davOnly
            ? "Zigvee Calendar, Reminders &amp; Contacts (\(xmlEscape(email)))"
            : "Zigvee Suite (\(xmlEscape(email)))"
        let profileID = davOnly
            ? "com.zigvee.profile.\(xmlEscape(sess.username)).dav"
            : "com.zigvee.profile.\(xmlEscape(sess.username))"

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>PayloadContent</key>
            <array>
        \(payloadEntries)
            </array>
            <key>PayloadDescription</key>
            <string>\(profileDesc)</string>
            <key>PayloadDisplayName</key>
            <string>\(profileName)</string>
            <key>PayloadIdentifier</key>
            <string>\(profileID)</string>
            <key>PayloadOrganization</key>
            <string>Zigvee</string>
            <key>PayloadRemovalDisallowed</key>
            <false/>
            <key>PayloadType</key>
            <string>Configuration</string>
            <key>PayloadUUID</key>
            <string>\(rootUUID)</string>
            <key>PayloadVersion</key>
            <integer>1</integer>
        </dict>
        </plist>
        """
        let safeUser = sess.username.replacingOccurrences(of: "\"", with: "")
        let fileSuffix = davOnly ? "-calendar-contacts" : ""
        server.sendResponse(
            fd: fd, status: 200, reason: "OK",
            contentType: "application/x-apple-aspen-config",
            extraHeaders: [
                "Content-Disposition": "attachment; filename=\"zigvee-\(safeUser)\(fileSuffix).mobileconfig\"",
                "Cache-Control": "no-store"
            ],
            body: Data(plist.utf8),
            headOnly: req.method == "HEAD"
        )
    }

    private func buildCombinedICS(calendarName: String, items: [String]) -> String {
        var lines: [String] = [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "PRODID:-//Zigvee//Zigvee CalDAV//EN",
            "CALSCALE:GREGORIAN",
            "X-WR-CALNAME:\(escapeICSText(calendarName))"
        ]
        for raw in items {
            let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            var insideComponent = false
            for line in normalized.components(separatedBy: "\n") {
                let upper = line.uppercased()
                if upper == "BEGIN:VEVENT" || upper == "BEGIN:VTODO" || upper == "BEGIN:VTIMEZONE" {
                    insideComponent = true
                }
                if insideComponent && !line.isEmpty {
                    lines.append(line)
                }
                if upper == "END:VEVENT" || upper == "END:VTODO" || upper == "END:VTIMEZONE" {
                    insideComponent = false
                }
            }
        }
        lines.append("END:VCALENDAR")
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    // MARK: - iCalendar (.ics), vCard (.vcf) & XML Parsers/Builders

    private struct ParsedICS {
        let uid: String
        let componentType: String
        let summary: String
        let dtstart: String
        let dtend: String
        let location: String
        let description: String
        let status: String
    }

    private func unfoldDAVLines(_ raw: String) -> [String] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var out: [String] = []
        for line in normalized.components(separatedBy: "\n") {
            if let first = line.first, (first == " " || first == "\t"), !out.isEmpty {
                out[out.count - 1] += String(line.dropFirst())
            } else {
                out.append(line)
            }
        }
        return out
    }

    private func parseICSFields(_ raw: String, fallbackUID: String) -> ParsedICS {
        let lines = unfoldDAVLines(raw)
        var compType = "VEVENT"
        var uid = fallbackUID
        var summary = ""
        var dtstart = ""
        var dtend = ""
        var location = ""
        var desc = ""
        var status = ""
        var inComp = false

        for line in lines {
            let up = line.uppercased()
            if up == "BEGIN:VTODO" { compType = "VTODO"; inComp = true; continue }
            if up == "BEGIN:VEVENT" { compType = "VEVENT"; inComp = true; continue }
            if up == "END:VTODO" || up == "END:VEVENT" { inComp = false; continue }
            guard inComp, let colon = line.firstIndex(of: ":") else { continue }
            let left = String(line[..<colon]).uppercased()
            let propName = left.split(separator: ";").first.map(String.init) ?? left
            let val = unescapeICSText(String(line[line.index(after: colon)...]))
            switch propName {
            case "UID": if !val.isEmpty { uid = val }
            case "SUMMARY": summary = val
            case "DTSTART": dtstart = val
            case "DTEND", "DUE": if dtend.isEmpty { dtend = val }
            case "LOCATION": location = val
            case "DESCRIPTION": desc = val
            case "STATUS": status = val.uppercased()
            default: break
            }
        }
        return ParsedICS(uid: uid, componentType: compType, summary: summary, dtstart: dtstart, dtend: dtend, location: location, description: desc, status: status)
    }

    private func unescapeICSText(_ s: String) -> String {
        s.replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\,", with: ",")
            .replacingOccurrences(of: "\\;", with: ";")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    private func escapeICSText(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,")
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    private func formatICSDate(_ raw: String, fallback: Date = Date()) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: #"^\d{8}(T\d{6}Z?)?$"#, options: .regularExpression) != nil {
            return trimmed
        }
        // Parse HTML datetime-local / ISO-8601 (e.g. 2026-12-30T14:00 or 2026-12-30)
        if trimmed.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
            return trimmed.replacingOccurrences(of: "-", with: "")
        }
        if trimmed.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}"#, options: .regularExpression) != nil {
            var digits = trimmed.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ":", with: "")
            if digits.count == 13 { digits += "00" } // YYYYMMDDTHHMM -> YYYYMMDDTHHMMSS
            return digits
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.string(from: fallback)
    }

    private func buildICS(uid: String, componentType: String, summary: String, dtstart: String, dtend: String, location: String, description: String, status: String) -> String {
        let stamp = formatICSDate("", fallback: Date())
        let startFormatted = formatICSDate(dtstart, fallback: Date())
        let endFormatted = dtend.isEmpty ? formatICSDate("", fallback: Date().addingTimeInterval(3600)) : formatICSDate(dtend)
        let isAllDay = startFormatted.count == 8

        var lines: [String] = [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "PRODID:-//Zigvee//Zigvee CalDAV//EN",
            "CALSCALE:GREGORIAN",
            "BEGIN:\(componentType)",
            "UID:\(uid)",
            "DTSTAMP:\(stamp)",
            "SUMMARY:\(escapeICSText(summary))"
        ]
        if componentType == "VTODO" {
            if !dtstart.isEmpty {
                lines.append(isAllDay ? "DUE;VALUE=DATE:\(startFormatted)" : "DUE:\(startFormatted)")
            }
            if !status.isEmpty { lines.append("STATUS:\(status)") }
        } else {
            lines.append(isAllDay ? "DTSTART;VALUE=DATE:\(startFormatted)" : "DTSTART:\(startFormatted)")
            if !dtend.isEmpty || !isAllDay {
                lines.append(endFormatted.count == 8 ? "DTEND;VALUE=DATE:\(endFormatted)" : "DTEND:\(endFormatted)")
            }
            if !status.isEmpty { lines.append("STATUS:\(status)") }
        }
        if !location.isEmpty { lines.append("LOCATION:\(escapeICSText(location))") }
        if !description.isEmpty { lines.append("DESCRIPTION:\(escapeICSText(description))") }
        lines.append("END:\(componentType)")
        lines.append("END:VCALENDAR")
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private struct ParsedVCard {
        let uid: String
        let fullName: String
        let email: String
        let phone: String
        let org: String
    }

    private func parseVCardFields(_ raw: String, fallbackUID: String) -> ParsedVCard {
        let lines = unfoldDAVLines(raw)
        var uid = fallbackUID
        var fn = ""
        var email = ""
        var phone = ""
        var org = ""
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let left = String(line[..<colon]).uppercased()
            let prop = left.split(separator: ";").first.map(String.init) ?? left
            let val = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            switch prop {
            case "UID": if !val.isEmpty { uid = val }
            case "FN": fn = val
            case "EMAIL": if email.isEmpty { email = val }
            case "TEL": if phone.isEmpty { phone = val }
            case "ORG": org = val.trimmingCharacters(in: CharacterSet(charactersIn: "; "))
            default: break
            }
        }
        return ParsedVCard(uid: uid, fullName: fn, email: email, phone: phone, org: org)
    }

    private func buildVCard(uid: String, fullName: String, email: String, phone: String, org: String) -> String {
        let parts = fullName.split(separator: " ", maxSplits: 1).map(String.init)
        let first = parts.first ?? fullName
        let last = parts.count > 1 ? parts[1] : ""
        var lines = [
            "BEGIN:VCARD",
            "VERSION:3.0",
            "PRODID:-//Zigvee//Zigvee CardDAV//EN",
            "UID:\(uid)",
            "FN:\(fullName)",
            "N:\(last);\(first);;;"
        ]
        if !org.isEmpty { lines.append("ORG:\(org)") }
        if !email.isEmpty { lines.append("EMAIL;TYPE=INTERNET:\(email)") }
        if !phone.isEmpty { lines.append("TEL;TYPE=CELL:\(phone)") }
        lines.append("END:VCARD")
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private func sanitizeDAVSlug(_ raw: String) -> String {
        let cleaned = raw.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return cleaned.isEmpty ? "personal" : String(cleaned.prefix(48))
    }

    private func normalizeHexColor(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("#") && (t.count == 7 || t.count == 9) {
            return String(t.prefix(7))
        }
        return t.hasPrefix("#") && t.count == 4 ? "#" + t.dropFirst().map { "\($0)\($0)" }.joined() : "#3b82f6"
    }

    private func stripICSExtension(_ name: String) -> String {
        name.lowercased().hasSuffix(".ics") ? String(name.dropLast(4)) : name
    }

    private func stripVCFExtension(_ name: String) -> String {
        name.lowercased().hasSuffix(".vcf") ? String(name.dropLast(4)) : name
    }

    private func extractXMLTagValue(_ xml: String, localName: String) -> String? {
        extractAllXMLTagValues(xml, localName: localName).first
    }

    private func extractAllXMLTagValues(_ xml: String, localName: String) -> [String] {
        let escaped = NSRegularExpression.escapedPattern(for: localName)
        let pattern = "<(?:[A-Za-z0-9_-]+:)?\(escaped)(?:\\s[^>]*)?>([^<]*)</(?:[A-Za-z0-9_-]+:)?\(escaped)>"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return []
        }
        let ns = xml as NSString
        return re.matches(in: xml, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard m.numberOfRanges >= 2 else { return nil }
            let val = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            return val.isEmpty ? nil : val
        }
    }

    private func serializeCalendar(_ row: SQLRow) -> [String: Any] {
        [
            "id": row.int64("id"),
            "slug": row.string("slug"),
            "name": row.string("display_name"),
            "description": row.string("description"),
            "color": row.string("color", default: "#3b82f6"),
            "components": row.string("components", default: "VEVENT,VTODO"),
            "ctag": row.string("ctag")
        ]
    }

    private func serializeCalendarItem(_ row: SQLRow) -> [String: Any] {
        [
            "id": row.int64("id"),
            "calendar_id": row.int64("calendar_id"),
            "calendar_name": row.string("calendar_name"),
            "calendar_color": row.string("calendar_color", default: "#3b82f6"),
            "uid": row.string("uid"),
            "component_type": row.string("component_type", default: "VEVENT"),
            "summary": row.string("summary"),
            "dtstart": row.string("dtstart"),
            "dtend": row.string("dtend"),
            "location": row.string("location"),
            "description": row.string("description"),
            "status": row.string("status"),
            "etag": row.string("etag")
        ]
    }

    private func serializeContact(_ row: SQLRow) -> [String: Any] {
        [
            "id": row.int64("id"),
            "uid": row.string("uid"),
            "full_name": row.string("full_name"),
            "email": row.string("email"),
            "phone": row.string("phone"),
            "org": row.string("org"),
            "etag": row.string("etag")
        ]
    }
}
