import Foundation

/// Op registry for the stock iOS 15 build.
/// Anything that needs Android's AccessibilityService / MediaProjection / root surface is listed in
/// `androidOnly` and answers `ok:false, error:"unsupported_on_stock_ios"` (see AgentCore).
enum AgentOps {

    /// Ops implemented by PixelAgent iOS. Order matches ios/README.md.
    static let supported: [String] = [
        // 상태 / 유틸
        "ping",
        "device_info",
        "battery_status",
        "keep_screen_on",
        "screen_brightness",
        // 화면 / 스트리밍 / 녹화
        "screenshot",
        "stream_status",
        "screen_record_start",
        "screen_record_stop",
        "screen_record_status",
        // 네트워크 진단
        "http_probe",
        "net_check",
        "dns_lookup",
        "proxy_forward",
        // 카메라 / 오디오 / TTS
        "camera_snap",
        "audio_record_start",
        "audio_record_stop",
        "audio_play",
        "audio_record_play",
        "tts_speak",
        "tts_stop",
        // 센서 / 위치
        "sensor_snapshot",
        "location_snapshot",
        // 딥링크 / 클립보드
        "deeplink",
        "clipboard_get",
        "clipboard_set",
        // 연락처 / 사진 / 캘린더 / 알림
        "contacts_query",
        "media_list",
        "media_thumbnail",
        "calendar_list",
        "calendar_add",
        "local_notify",
        // 파일 / 설정
        "file_list",
        "file_read",
        "file_write",
        "file_delete",
        "config_export",
        "config_import"
    ]

    /// Accepted aliases -> canonical op name.
    static let aliases: [String: String] = [
        "audio_record_play": "audio_play",
        "info": "device_info"
    ]

    /// Android-only ops (require AccessibilityService, MediaProjection, root, SMS, etc.).
    /// They are rejected with error "unsupported_on_stock_ios".
    static let androidOnly: [String] = [
        "dump", "tap", "long_click", "swipe", "scroll", "unlock", "wait_for_text", "wait_for_text_contains",
        "click_text", "click_text_contains", "click_id", "click_desc", "input_text", "press",
        "app_start", "app_current", "app_list", "screen_on", "wake", "sleep", "key_event",
        "ime_input", "ime_status", "pinch", "gesture", "record_start", "record_stop", "record_status",
        "screen_diff", "wait_for_change", "app_permissions", "app_export_apk", "self_update",
        "boot_auto_start_config", "agent_goal", "agent_goal_status", "agent_goal_stop",
        "overlay_hud", "overlay_pointer", "otp_watch_fill", "usage_stats", "alarm_set", "timer_set",
        "mock_location_set", "mock_location_clear", "sms_list", "logcat_tail", "device_stats",
        "token_manage", "audit_logs", "stream_config", "macro_set", "macro_list", "macro_delete",
        "macro_run", "macro_history", "watchdog_config", "watchdog_status", "tunnel_failover_config",
        "mdns", "hub_peers_set", "hub_peers_list", "hub_broadcast", "rate_limit_config",
        "webhook_set", "webhook_list", "webhook_delete", "find_and_tap", "find_nodes", "image_tap",
        "paste_text", "smart_scroll", "screen_find_color", "rotate", "system_set", "system_status",
        "app_info", "app_settings", "app_install", "app_uninstall", "file_pull", "file_push",
        "notifications_list", "notification_action", "notification_dismiss", "notification_reply"
    ]

    static let supportedSet: Set<String> = Set(supported)
    static let androidOnlySet: Set<String> = Set(androidOnly)

    static func canonical(_ op: String) -> String {
        let trimmed = op.trimmingCharacters(in: .whitespacesAndNewlines)
        if let target = aliases[trimmed] { return target }
        return trimmed
    }

    static func isSupported(_ op: String) -> Bool {
        return supportedSet.contains(canonical(op))
    }

    static func isAndroidOnly(_ op: String) -> Bool {
        let c = canonical(op)
        return androidOnlySet.contains(c) && !supportedSet.contains(c)
    }
}
