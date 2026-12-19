import Foundation
import AVFoundation
import Photos
import Contacts
import EventKit
import CoreLocation
import UserNotifications
import UIKit

enum PermissionKind: String, CaseIterable, Identifiable {
    case camera
    case microphone
    case location
    case contacts
    case photos
    case calendar
    case notifications

    var id: String { rawValue }

    var title: String {
        switch self {
        case .camera: return "카메라"
        case .microphone: return "마이크"
        case .location: return "위치"
        case .contacts: return "연락처"
        case .photos: return "사진"
        case .calendar: return "캘린더"
        case .notifications: return "알림"
        }
    }

    var iconName: String {
        switch self {
        case .camera: return "camera.fill"
        case .microphone: return "mic.fill"
        case .location: return "location.fill"
        case .contacts: return "person.2.fill"
        case .photos: return "photo.fill"
        case .calendar: return "calendar"
        case .notifications: return "bell.fill"
        }
    }

    var purpose: String {
        switch self {
        case .camera: return "camera_snap — 전/후면 카메라 사진 촬영"
        case .microphone: return "audio_record_start/stop — 마이크 녹음"
        case .location: return "location_snapshot — 현재 위치 조회"
        case .contacts: return "contacts_query — 연락처 조회"
        case .photos: return "media_list/thumbnail — 사진·동영상 목록/썸네일"
        case .calendar: return "calendar_list/add — 캘린더 일정 조회/추가"
        case .notifications: return "local_notify — 로컬 알림 표시"
        }
    }
}

enum PermissionState: String {
    case authorized
    case limited
    case denied
    case restricted
    case notDetermined
    case unknown

    var label: String {
        switch self {
        case .authorized: return "허용됨"
        case .limited: return "제한된 접근 허용"
        case .denied: return "거부됨"
        case .restricted: return "제한됨"
        case .notDetermined: return "미결정"
        case .unknown: return "알 수 없음"
        }
    }

    var isGranted: Bool {
        return self == .authorized || self == .limited
    }
}

/// Reads and requests the iOS permission set used by the RPC ops.
final class PermissionCenter: NSObject, CLLocationManagerDelegate {

    static let shared = PermissionCenter()

    private let locationManager = CLLocationManager()
    private let eventStore = EKEventStore()
    private var locationCompletion: ((PermissionState) -> Void)?
    private var notificationCache: PermissionState = .unknown

    private override init() {
        super.init()
        locationManager.delegate = self
    }

    // MARK: - Status

    func status(_ kind: PermissionKind) -> PermissionState {
        switch kind {
        case .camera:
            return PermissionCenter.mapAV(AVCaptureDevice.authorizationStatus(for: .video))
        case .microphone:
            switch AVAudioSession.sharedInstance().recordPermission {
            case .granted: return .authorized
            case .denied: return .denied
            case .undetermined: return .notDetermined
            @unknown default: return .unknown
            }
        case .location:
            return PermissionCenter.mapLocation(locationManager.authorizationStatus)
        case .contacts:
            return PermissionCenter.mapContact(CNContactStore.authorizationStatus(for: .contacts))
        case .photos:
            return PermissionCenter.mapPhoto(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        case .calendar:
            let st = EKEventStore.authorizationStatus(for: .event)
            switch st {
            case .authorized: return .authorized
            case .denied: return .denied
            case .restricted: return .restricted
            case .notDetermined: return .notDetermined
            @unknown default:
                return st.rawValue >= 3 ? .authorized : .unknown
            }
        case .notifications:
            return notificationCache
        }
    }

    func refreshAll(completion: @escaping ([PermissionKind: PermissionState]) -> Void) {
        var result: [PermissionKind: PermissionState] = [:]
        for kind in PermissionKind.allCases where kind != .notifications {
            result[kind] = status(kind)
        }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let st = PermissionCenter.mapNotification(settings.authorizationStatus)
            DispatchQueue.main.async {
                self?.notificationCache = st
                result[.notifications] = st
                completion(result)
            }
        }
    }

    // MARK: - Request

    func request(_ kind: PermissionKind, completion: @escaping (PermissionState) -> Void) {
        switch kind {
        case .camera:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                self.finish(granted ? .authorized : .denied, completion)
            }
        case .microphone:
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                self.finish(granted ? .authorized : .denied, completion)
            }
        case .photos:
            PHPhotoLibrary.requestAuthorization { status in
                self.finish(PermissionCenter.mapPhoto(status), completion)
            }
        case .contacts:
            CNContactStore().requestAccess(for: .contacts) { granted, _ in
                self.finish(granted ? .authorized : .denied, completion)
            }
        case .calendar:
            eventStore.requestAccess(to: .event) { granted, _ in
                self.finish(granted ? .authorized : .denied, completion)
            }
        case .notifications:
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                self.finish(granted ? .authorized : .denied, completion)
            }
        case .location:
            let current = PermissionCenter.mapLocation(locationManager.authorizationStatus)
            if current == .notDetermined {
                locationCompletion = completion
                DispatchQueue.main.async {
                    self.locationManager.requestWhenInUseAuthorization()
                }
            } else {
                completion(current)
            }
        }
    }

    private func finish(_ state: PermissionState, _ completion: @escaping (PermissionState) -> Void) {
        DispatchQueue.main.async {
            completion(state)
        }
    }

    // MARK: - CLLocationManagerDelegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let state = PermissionCenter.mapLocation(manager.authorizationStatus)
        if state != .notDetermined, let completion = locationCompletion {
            locationCompletion = nil
            DispatchQueue.main.async {
                completion(state)
            }
        }
    }

    // MARK: - Mapping

    static func mapAV(_ status: AVAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .unknown
        }
    }

    static func mapLocation(_ status: CLAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorizedAlways, .authorizedWhenInUse: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .unknown
        }
    }

    static func mapContact(_ status: CNAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .unknown
        }
    }

    static func mapPhoto(_ status: PHAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: return .authorized
        case .limited: return .limited
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .unknown
        }
    }

    static func mapNotification(_ status: UNAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: return .authorized
        case .provisional: return .limited
        case .ephemeral: return .authorized
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .unknown
        }
    }
}
