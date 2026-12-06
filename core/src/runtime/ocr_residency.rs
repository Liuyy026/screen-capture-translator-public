//! A short, sequential OCR reuse window for chapter translation.
use std::{sync::Arc, time::Duration};
use tokio::{sync::{watch, Mutex}, time::Instant};
use crate::models::images::ImageModels;

const IDLE_WINDOW: Duration = Duration::from_secs(25);

pub(super) type Deadline = watch::Sender<Option<Instant>>;

pub(super) fn arm(timer: &Deadline) {
    timer.send_replace(Some(Instant::now() + IDLE_WINDOW));
}

async fn wait_until_idle(deadline: Instant, normal: impl Fn() -> bool) {
    while normal() && Instant::now() < deadline {
        tokio::time::sleep_until(deadline.min(Instant::now() + Duration::from_secs(1))).await;
    }
}

pub(super) async fn monitor(models: Arc<Mutex<ImageModels>>, timer: Deadline) {
    let mut changes = timer.subscribe();
    loop {
        let deadline = *changes.borrow_and_update();
        if let Some(deadline) = deadline {
            tokio::select! {
                biased;
                _ = changes.changed() => continue,
                () = wait_until_idle(deadline, normal_memory_pressure) => {}
            }
            let mut models = models.lock().await;
            // OCR start, explicit release and timer expiry serialize on this lock.
            if *timer.borrow() == Some(deadline) {
                timer.send_replace(None);
                if let Err(error) = models.release_ocr().await {
                    eprintln!("闲置 OCR 释放失败：{error}");
                }
            }
        } else {
            let _ = changes.changed().await;
        }
    }
}

const PAGES_PER_BATCH: usize = 4;
const MAX_TRANSLATION_WAIT: Duration = Duration::from_secs(60);

pub(super) fn has_next_in_batch(index: usize, total: usize) -> bool {
    let done = index + 1;
    done < total && !done.is_multiple_of(PAGES_PER_BATCH)
}

#[cfg(target_os = "macos")]
pub(crate) fn normal_memory_pressure() -> bool {
    // Darwin reports the DISPATCH_MEMORYPRESSURE_* level. An unavailable or
    // unrecognized reading uses the release-before-translation path.
    let mut level: libc::c_int = 0;
    let mut length = size_of_val(&level);
    let status = unsafe {
        libc::sysctlbyname(
            c"kern.memorystatus_vm_pressure_level".as_ptr(),
            (&raw mut level).cast(),
            &mut length,
            std::ptr::null_mut(),
            0,
        )
    };
    status == 0 && length == size_of_val(&level) && level == 1
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn normal_memory_pressure() -> bool { false }

pub(super) async fn wait_for_release() {
    // A local language/vision model can start allocating only after it receives
    // the translation request. Recheck while that request is in flight.
    let _ = tokio::time::timeout(MAX_TRANSLATION_WAIT, async {
        loop {
            tokio::time::sleep(Duration::from_secs(1)).await;
            if !normal_memory_pressure() { break; }
        }
    }).await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn idle_wait_ends_on_either_pressure_or_deadline() {
        let now = Instant::now();
        tokio::time::timeout(Duration::from_secs(1), wait_until_idle(now + IDLE_WINDOW, || false)).await.unwrap();
        tokio::time::timeout(Duration::from_secs(1), wait_until_idle(now, || true)).await.unwrap();
        assert!(tokio::time::timeout(Duration::from_millis(2), wait_until_idle(now + IDLE_WINDOW, || true)).await.is_err());
    }

    #[test]
    fn releases_at_batch_boundaries_and_on_last_page() {
        let policy = |total| (0..total).map(|i| has_next_in_batch(i, total)).collect::<Vec<_>>();
        assert_eq!(policy(1), [false]);
        assert_eq!(policy(2), [true, false]);
        assert_eq!(policy(9), [true, true, true, false, true, true, true, false, false]);
    }
}
