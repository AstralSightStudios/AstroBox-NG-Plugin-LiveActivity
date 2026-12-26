pub mod core {
    use crate::models::*;
    use anyhow::Result;

    #[cfg(has_macos_activitykit)]
    use std::ffi::{c_char, CString};

    #[cfg(has_macos_activitykit)]
    extern "C" {
        fn ab_macos_live_activity_is_available() -> bool;
        fn ab_macos_live_activity_cleanup_orphans();
        fn ab_macos_live_activity_create(json_ptr: *const c_char) -> i32;
        fn ab_macos_live_activity_update(json_ptr: *const c_char) -> i32;
        fn ab_macos_live_activity_remove(json_ptr: *const c_char) -> i32;
    }

    pub fn init_live_activity() {
        #[cfg(has_macos_activitykit)]
        unsafe {
            if ab_macos_live_activity_is_available() {
                ab_macos_live_activity_cleanup_orphans();
            }
        }
    }

    pub fn create_live_activity(
        _self: &impl Sized,
        payload: CreateLiveActivityRequest,
    ) -> Result<()> {
        #[cfg(has_macos_activitykit)]
        {
            let json = serde_json::to_string(&payload)?;
            let c_json = CString::new(json)?;
            let rc = unsafe { ab_macos_live_activity_create(c_json.as_ptr()) };
            if rc < 0 {
                corelib::bail_site!("Failed to decode macOS live activity create payload");
            }
            return Ok(());
        }

        #[cfg(not(has_macos_activitykit))]
        {
            let _ = payload;
            Ok(())
        }
    }

    pub fn update_live_activity(
        _self: &impl Sized,
        payload: UpdateLiveActivityRequest,
    ) -> Result<()> {
        #[cfg(has_macos_activitykit)]
        {
            let json = serde_json::to_string(&payload)?;
            let c_json = CString::new(json)?;
            let rc = unsafe { ab_macos_live_activity_update(c_json.as_ptr()) };
            if rc < 0 {
                corelib::bail_site!("Failed to decode macOS live activity update payload");
            }
            return Ok(());
        }

        #[cfg(not(has_macos_activitykit))]
        {
            let _ = payload;
            Ok(())
        }
    }

    pub fn remove_live_activity(_self: &impl Sized, payload: RemoveLiveActivityRequest) -> Result<()> {
        #[cfg(has_macos_activitykit)]
        {
            let json = serde_json::to_string(&payload)?;
            let c_json = CString::new(json)?;
            let rc = unsafe { ab_macos_live_activity_remove(c_json.as_ptr()) };
            if rc < 0 {
                corelib::bail_site!("Failed to decode macOS live activity remove payload");
            }
            return Ok(());
        }

        #[cfg(not(has_macos_activitykit))]
        {
            let _ = payload;
            Ok(())
        }
    }

    #[cfg(all(test, has_macos_activitykit))]
    mod tests {
        use super::*;
        use std::collections::HashMap;

        #[test]
        fn native_activity_ffi_links_and_reports_unavailable_in_bare_test_binary() {
            // Bare `cargo test` runs outside an `.app` bundle, so native ActivityKit
            // must cleanly report unavailable without panicking or erroring.
            assert!(!unsafe { ab_macos_live_activity_is_available() });

            let req = CreateLiveActivityRequest {
                activity_content_v: 1,
                activity_content: ActivityContent::TaskQueue(ActivityContentTaskQueue {
                    id: "unit-test-1".to_string(),
                    title: "正在安装".to_string(),
                    text: "正在推送资源".to_string(),
                    task_name: "HyperBox".to_string(),
                    task_type: "快应用".to_string(),
                    task_icon: String::new(),
                    state: HashMap::from([
                        ("percent".to_string(), "10".to_string()),
                        ("progress".to_string(), "0.1".to_string()),
                    ]),
                }),
            };
            let json = serde_json::to_string(&req).unwrap();
            let c_json = CString::new(json).unwrap();
            let rc = unsafe { ab_macos_live_activity_create(c_json.as_ptr()) };
            assert_eq!(rc, 1);
        }
    }
}
