import Foundation
import UIKit
import Contacts
import Photos
import EventKit
import UserNotifications

/// Contacts / photos / calendar / local notification ops.
enum DataOps {

    private static let eventStore = EKEventStore()

    static func handle(_ op: String, _ params: PAObject) throws -> PAObject {
        switch op {
        case "contacts_query": return contactsQuery(params)
        case "media_list": return mediaList(params)
        case "media_thumbnail": return mediaThumbnail(params)
        case "calendar_list": return calendarList(params)
        case "calendar_add": return calendarAdd(params)
        case "local_notify": return localNotify(params)
        default: throw PAAgentError("unknown op: \(op)")
        }
    }

    // MARK: - Permission helpers

    private static func permissionError(_ op: String, _ kind: String, _ statusName: String, _ permissionTitle: String) -> PAObject {
        return [
            "ok": false,
            "op": op,
            "permission_granted": false,
            "status": statusName,
            "error": "\(kind)_permission_denied: grant \(permissionTitle) permission in the PixelAgent app (Permissions tab)"
        ]
    }

    private static func contactStatusName(_ status: CNAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not_determined"
        @unknown default: return "unknown"
        }
    }

    private static func photoStatusName(_ status: PHAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "authorized"
        case .limited: return "limited"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not_determined"
        @unknown default: return "unknown"
        }
    }

    private static func calendarStatusName() -> String {
        let status = EKEventStore.authorizationStatus(for: .event)
        switch status {
        case .notDetermined: return "not_determined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        @unknown default:
            // iOS 17+: fullAccess / writeOnly — rawValue >= 3 means access was granted.
            return status.rawValue >= 3 ? "authorized" : "unknown"
        }
    }

    private static func calendarAuthorized() -> Bool {
        return calendarStatusName() == "authorized"
    }

    // MARK: - contacts_query

    static func contactsQuery(_ params: PAObject) -> PAObject {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        let sName = contactStatusName(status)
        guard status == .authorized else {
            return permissionError("contacts_query", "contacts", sName, "Contacts")
        }
        let query = PAJSON.stringValue(params["query"], "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let limit = PAHttpUtil.clampInt(PAJSON.intValue(params["limit"], 50), 1, 500)

        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactMiddleNameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactJobTitleKey as CNKeyDescriptor,
            CNContactNicknameKey as CNKeyDescriptor
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.unifyResults = true

        let store = CNContactStore()
        var contacts: PAArray = []
        var scanned = 0
        let compactQuery = query.replacingOccurrences(of: " ", with: "")
        do {
            try store.enumerateContacts(with: request) { contact, stopPointer in
                scanned += 1
                let family = contact.familyName
                let given = contact.givenName
                let fullName = [family, given].filter { !$0.isEmpty }.joined(separator: " ")
                let phones: [String] = contact.phoneNumbers.map { $0.value.stringValue }
                let emails: [String] = contact.emailAddresses.map { String($0.value) }
                var matched = query.isEmpty
                if !matched {
                    var parts: [String] = [fullName, family + given, contact.organizationName, contact.nickname, contact.jobTitle]
                    parts.append(contentsOf: phones)
                    parts.append(contentsOf: emails)
                    let haystack = parts.joined(separator: " ").lowercased()
                    matched = haystack.contains(query)
                    if !matched && !compactQuery.isEmpty {
                        matched = haystack.replacingOccurrences(of: " ", with: "").contains(compactQuery)
                    }
                }
                if matched {
                    let displayName = fullName.isEmpty ? contact.organizationName : fullName
                    contacts.append([
                        "id": contact.identifier,
                        "name": displayName,
                        "given_name": given,
                        "family_name": family,
                        "middle_name": contact.middleName,
                        "organization": contact.organizationName,
                        "job_title": contact.jobTitle,
                        "nickname": contact.nickname,
                        "phones": phones,
                        "emails": emails
                    ])
                    if contacts.count >= limit { stopPointer.pointee = true }
                }
            }
        } catch {
            return [
                "ok": false,
                "op": "contacts_query",
                "error": "contacts_query_failed: \(error.localizedDescription)"
            ]
        }
        return [
            "ok": true,
            "op": "contacts_query",
            "query": query,
            "limit": limit,
            "count": contacts.count,
            "truncated": contacts.count >= limit,
            "total_scanned": scanned,
            "contacts": contacts,
            "limited_access": contactStatusName(CNContactStore.authorizationStatus(for: .contacts)) != "authorized"
        ]
    }

    // MARK: - media_list

    private static func photoAuthorized() -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    private static func assetObject(_ asset: PHAsset) -> PAObject {
        let created = asset.creationDate ?? Date(timeIntervalSince1970: 0)
        let modified = asset.modificationDate ?? created
        var o: PAObject = [
            "id": asset.localIdentifier,
            "type": asset.mediaType == .video ? "video" : (asset.mediaType == .audio ? "audio" : "photo"),
            "width": asset.pixelWidth,
            "height": asset.pixelHeight,
            "created_ms": PAHttpUtil.msFromDate(created),
            "modified_ms": PAHttpUtil.msFromDate(modified),
            "favorite": asset.isFavorite,
            "hidden": asset.isHidden,
            "orientation": asset.orientation.rawValue
        ]
        if asset.mediaType == .video {
            o["duration_s"] = PAJSON.round(asset.duration, 2)
        }
        if let res = PHAssetResource.assetResources(for: asset).first {
            o["filename"] = res.originalFilename
            o["uti"] = res.uniformTypeIdentifier
        }
        return o
    }

    static func mediaList(_ params: PAObject) -> PAObject {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let sName = photoStatusName(status)
        guard photoAuthorized() else {
            return permissionError("media_list", "media", sName, "Photos")
        }
        let typeRaw = PAJSON.stringValue(params["type"], "all").trimmingCharacters(in: .whitespaces).lowercased()
        let limit = PAHttpUtil.clampInt(PAJSON.intValue(params["limit"], 50), 1, 500)
        let offset = PAHttpUtil.clampInt(PAJSON.intValue(params["offset"], 0), 0, 1000000)
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        if typeRaw == "photo" || typeRaw == "image" {
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        } else if typeRaw == "video" {
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        }
        let fetch = PHAsset.fetchAssets(with: options)
        let total = fetch.count
        var assets: PAArray = []
        var index = offset
        while index < total && assets.count < limit {
            let asset = fetch.object(at: index)
            assets.append(assetObject(asset))
            index += 1
        }
        return [
            "ok": true,
            "op": "media_list",
            "type": typeRaw,
            "limit": limit,
            "offset": offset,
            "count": assets.count,
            "total": total,
            "limited_access": status == .limited,
            "assets": assets
        ]
    }

    // MARK: - media_thumbnail

    static func mediaThumbnail(_ params: PAObject) -> PAObject {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let sName = photoStatusName(status)
        guard photoAuthorized() else {
            return permissionError("media_thumbnail", "media", sName, "Photos")
        }
        let id = PAJSON.stringValue(params["id"], PAJSON.stringValue(params["asset_id"], "")).trimmingCharacters(in: .whitespaces)
        if id.isEmpty {
            return ["ok": false, "op": "media_thumbnail", "error": "missing param: id"]
        }
        let sizeRaw = PAJSON.has(params, "max_px") ? PAJSON.intValue(params["max_px"], 256) : PAJSON.intValue(params["size"], 256)
        let maxPx = PAHttpUtil.clampInt(sizeRaw, 16, 4096)
        let quality = PAHttpUtil.clampInt(PAJSON.intValue(params["quality"], 70), 1, 100)

        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
        guard let asset = fetch.firstObject else {
            return ["ok": false, "op": "media_thumbnail", "error": "media_not_found: \(id)"]
        }
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        let target = CGSize(width: maxPx, height: maxPx)
        var resultImage: UIImage?
        PHImageManager.default().requestImage(for: asset, targetSize: target, contentMode: .aspectFit, options: options) { image, _ in
            if let image = image, resultImage == nil {
                resultImage = image
            }
        }
        guard let image = resultImage, let encoded = ImageUtil.encode(image, maxWidth: 0, quality: quality) else {
            return ["ok": false, "op": "media_thumbnail", "error": "media_thumbnail_failed: could not render a thumbnail for \(id) (the asset may be stored only in iCloud)"]
        }
        return [
            "ok": true,
            "op": "media_thumbnail",
            "id": id,
            "media_type": asset.mediaType == .video ? "video" : "photo",
            "width": encoded.width,
            "height": encoded.height,
            "bytes": encoded.data.count,
            "format": "jpeg",
            "mime": "image/jpeg",
            "quality": quality,
            "max_px": maxPx,
            "image_base64": PAHttpUtil.base64(encoded.data)
        ]
    }

    // MARK: - calendar_list

    private static func eventToObject(_ event: EKEvent) -> PAObject {
        let startMs = PAHttpUtil.msFromDate(event.startDate)
        let endMs = PAHttpUtil.msFromDate(event.endDate)
        var o: PAObject = [
            "id": event.eventIdentifier ?? "",
            "title": event.title ?? "",
            "location": event.location ?? "",
            "notes": event.notes ?? "",
            "start_ms": startMs,
            "end_ms": endMs,
            "begin_ms": startMs,
            "begin_iso": PAHttpUtil.isoString(ms: startMs),
            "end_iso": PAHttpUtil.isoString(ms: endMs),
            "all_day": event.isAllDay,
            "calendar": event.calendar?.title ?? "",
            "calendar_id": event.calendar?.calendarIdentifier ?? "",
            "has_alarms": !(event.alarms?.isEmpty ?? true),
            "duration_ms": PAJSON.round(event.duration * 1000.0, 0),
            "availability": event.availability.rawValue
        ]
        if let url = event.url {
            o["url"] = url.absoluteString
        }
        if let structured = event.structuredLocation?.name, !structured.isEmpty {
            o["structured_location"] = structured
        }
        return o
    }

    private static func parseStartMs(_ params: PAObject, _ keys: [String]) -> Int64? {
        for k in keys {
            if PAJSON.has(params, k) {
                let v = params[k]
                if let s = v as? String, let parsed = PAHttpUtil.parseIsoMs(s) { return parsed }
                let i = PAJSON.int64Value(v, -1)
                if i >= 0 { return i }
            }
        }
        return nil
    }

    static func calendarList(_ params: PAObject) -> PAObject {
        let sName = calendarStatusName()
        guard calendarAuthorized() else {
            return permissionError("calendar_list", "calendar", sName, "Calendars")
        }
        let now = PAHttpUtil.nowMs()
        let days = PAHttpUtil.clampInt(PAJSON.intValue(params["days"], 7), 1, 366)
        let limit = PAHttpUtil.clampInt(PAJSON.intValue(params["limit"], 100), 1, 500)
        let fromMs = parseStartMs(params, ["from_ms", "begin_ms", "since_ms", "from_iso", "begin_iso"]) ?? now
        let toMs = parseStartMs(params, ["to_ms", "end_ms", "until_ms", "to_iso", "end_iso"]) ?? (fromMs + Int64(days) * 86400000)
        if toMs <= fromMs {
            return ["ok": false, "op": "calendar_list", "error": "invalid_time_range: to_ms must be greater than from_ms"]
        }
        var calendars: [EKCalendar]? = nil
        let calendarId = PAJSON.stringValue(params["calendar_id"], "").trimmingCharacters(in: .whitespaces)
        if !calendarId.isEmpty {
            if let cal = eventStore.calendar(withIdentifier: calendarId) {
                calendars = [cal]
            } else {
                return ["ok": false, "op": "calendar_list", "error": "calendar_not_found: \(calendarId)"]
            }
        }
        let predicate = eventStore.predicateForEvents(withStart: Date(timeIntervalSince1970: Double(fromMs) / 1000.0), end: Date(timeIntervalSince1970: Double(toMs) / 1000.0), calendars: calendars)
        let matched = eventStore.events(matching: predicate).sorted { $0.startDate < $1.startDate }
        let total = matched.count
        var events: PAArray = []
        for ev in matched.prefix(limit) {
            events.append(eventToObject(ev))
        }
        var res: PAObject = [
            "ok": true,
            "op": "calendar_list",
            "from_ms": fromMs,
            "to_ms": toMs,
            "begin_iso": PAHttpUtil.isoString(ms: fromMs),
            "end_iso": PAHttpUtil.isoString(ms: toMs),
            "days": days,
            "limit": limit,
            "count": events.count,
            "total": total,
            "truncated": total > events.count,
            "events": events
        ]
        if let cid = calendars?.first?.calendarIdentifier { res["calendar_id"] = cid }
        return res
    }

    // MARK: - calendar_add

    static func calendarAdd(_ params: PAObject) -> PAObject {
        let sName = calendarStatusName()
        guard calendarAuthorized() else {
            return permissionError("calendar_add", "calendar", sName, "Calendars")
        }
        let title = PAJSON.stringValue(params["title"], "").trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty {
            return ["ok": false, "op": "calendar_add", "error": "missing param: title"]
        }
        guard let startMs = parseStartMs(params, ["start_ms", "begin_ms", "start_iso", "begin_iso"]) else {
            return ["ok": false, "op": "calendar_add", "error": "missing param: start_ms (or start_iso)"]
        }
        let endMs = parseStartMs(params, ["end_ms", "end_iso"]) ?? (startMs + 3600000)
        if endMs <= startMs {
            return ["ok": false, "op": "calendar_add", "error": "invalid_time_range: end_ms must be greater than start_ms"]
        }
        var calendar: EKCalendar?
        let calendarId = PAJSON.stringValue(params["calendar_id"], "").trimmingCharacters(in: .whitespaces)
        if !calendarId.isEmpty {
            calendar = eventStore.calendar(withIdentifier: calendarId)
            if calendar == nil {
                return ["ok": false, "op": "calendar_add", "error": "calendar_not_found: \(calendarId)"]
            }
        } else {
            calendar = eventStore.defaultCalendarForNewEvents
        }
        guard let targetCalendar = calendar else {
            return ["ok": false, "op": "calendar_add", "error": "calendar_unavailable: no default calendar for new events"]
        }
        let event = EKEvent(eventStore: eventStore)
        event.calendar = targetCalendar
        event.title = title
        event.startDate = Date(timeIntervalSince1970: Double(startMs) / 1000.0)
        event.endDate = Date(timeIntervalSince1970: Double(endMs) / 1000.0)
        event.isAllDay = PAJSON.boolValue(params["all_day"], false)
        let location = PAJSON.stringValue(params["location"], "")
        if !location.isEmpty { event.location = location }
        let notes = PAJSON.stringValue(params["notes"], PAJSON.stringValue(params["description"], ""))
        if !notes.isEmpty { event.notes = notes }
        if let urlString = params["url"] as? String, let url = URL(string: urlString) { event.url = url }
        let reminderMinutes = PAJSON.intValue(params["reminder_minutes"], 0)
        if reminderMinutes > 0 {
            event.addAlarm(EKAlarm(relativeOffset: TimeInterval(-reminderMinutes * 60)))
        }
        do {
            try eventStore.save(event, span: .thisEvent, commit: true)
        } catch {
            return [
                "ok": false,
                "op": "calendar_add",
                "error": "calendar_save_failed: \(error.localizedDescription)"
            ]
        }
        var res: PAObject = [
            "ok": true,
            "op": "calendar_add",
            "saved": true,
            "id": event.eventIdentifier ?? "",
            "title": title,
            "start_ms": startMs,
            "end_ms": endMs,
            "begin_ms": startMs,
            "begin_iso": PAHttpUtil.isoString(ms: startMs),
            "end_iso": PAHttpUtil.isoString(ms: endMs),
            "all_day": event.isAllDay,
            "location": location,
            "notes": notes,
            "calendar": targetCalendar.title ?? "",
            "calendar_id": targetCalendar.calendarIdentifier,
            "reminder_minutes": reminderMinutes
        ]
        if let url = event.url { res["url"] = url.absoluteString }
        return res
    }

    // MARK: - local_notify

    private static func notificationSettings(_ center: UNUserNotificationCenter) -> UNNotificationSettings? {
        let sem = DispatchSemaphore(value: 0)
        var out: UNNotificationSettings?
        center.getNotificationSettings { settings in
            out = settings
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + .seconds(5))
        return out
    }

    private static func notificationStatusName(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .notDetermined: return "not_determined"
        case .provisional: return "provisional"
        case .ephemeral: return "ephemeral"
        @unknown default: return "unknown"
        }
    }

    static func localNotify(_ params: PAObject) -> PAObject {
        let center = UNUserNotificationCenter.current()
        guard let settings = notificationSettings(center) else {
            return ["ok": false, "op": "local_notify", "error": "notification_settings_unavailable: could not read UNNotificationSettings"]
        }
        var statusName = notificationStatusName(settings.authorizationStatus)
        var granted = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional || settings.authorizationStatus == .ephemeral
        if settings.authorizationStatus == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            var allowed = false
            center.requestAuthorization(options: [.alert, .sound, .badge]) { ok, _ in
                allowed = ok
                sem.signal()
            }
            let r = sem.wait(timeout: .now() + .seconds(20))
            granted = (r != .timedOut) && allowed
            statusName = granted ? "authorized" : "denied"
        }
        if !granted {
            return [
                "ok": false,
                "op": "local_notify",
                "permission_granted": false,
                "status": statusName,
                "error": "notification_permission_denied: grant Notifications permission in the PixelAgent app (Permissions tab)"
            ]
        }

        let title = PAJSON.stringValue(params["title"], "PixelAgent")
        let body = PAJSON.stringValue(params["body"], PAJSON.stringValue(params["message"], ""))
        let delayMs = max(0, PAJSON.intValue(params["delay_ms"], 0))
        let identifier = PAJSON.stringValue(params["id"], "pixelagent-local-\(PAHttpUtil.nowMs())")

        let content = UNMutableNotificationContent()
        content.title = title
        if !body.isEmpty { content.body = body }
        let subtitle = PAJSON.stringValue(params["subtitle"], "")
        if !subtitle.isEmpty { content.subtitle = subtitle }
        content.sound = UNNotificationSound.default
        content.userInfo = ["source": "pixelagent", "op": "local_notify"]
        if let badge = params["badge"] {
            let n = PAJSON.intValue(badge, -1)
            if n >= 0 { content.badge = NSNumber(value: n) }
        }

        var trigger: UNNotificationTrigger? = nil
        if delayMs > 0 {
            let interval = max(0.1, Double(delayMs) / 1000.0)
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)

        let sem = DispatchSemaphore(value: 0)
        var addError: Error?
        center.add(request) { error in
            addError = error
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + .seconds(10))
        if let err = addError {
            return [
                "ok": false,
                "op": "local_notify",
                "error": "local_notify_failed: \(err.localizedDescription)"
            ]
        }
        return [
            "ok": true,
            "op": "local_notify",
            "scheduled": true,
            "delivered": delayMs <= 0,
            "id": identifier,
            "title": title,
            "body": body,
            "delay_ms": delayMs,
            "status": statusName,
            "timestamp_ms": PAHttpUtil.nowMs()
        ]
    }
}
