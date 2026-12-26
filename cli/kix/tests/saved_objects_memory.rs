//! How much memory reading saved objects takes. A binary of its own, because
//! it counts every allocation of the process.

use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};

use kix::cluster::saved::SavedObjects;
use serde_json::{Value, json};

static NOW: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

struct Counting;

unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let p = unsafe { System.alloc(layout) };
        if !p.is_null() {
            let now = NOW.fetch_add(layout.size(), Relaxed) + layout.size();
            PEAK.fetch_max(now, Relaxed);
        }
        p
    }

    unsafe fn dealloc(&self, p: *mut u8, layout: Layout) {
        unsafe { System.dealloc(p, layout) };
        NOW.fetch_sub(layout.size(), Relaxed);
    }
}

#[global_allocator]
static COUNTING: Counting = Counting;

/// Run `f` and return its result with the most bytes it held at once.
fn peak_during<T>(f: impl FnOnce() -> T) -> (T, usize) {
    let start = NOW.load(Relaxed);
    PEAK.store(start, Relaxed);
    let out = f();
    (out, PEAK.load(Relaxed) - start)
}

fn config_map(i: usize) -> Value {
    let keys = |prefix: &str| -> serde_json::Map<String, Value> {
        (0..40)
            .map(|k| (format!("{prefix}key-{k}"), json!({})))
            .collect()
    };
    json!({
        "apiVersion": "v1",
        "kind": "ConfigMap",
        "metadata": {
            "name": format!("config-{i}"),
            "namespace": "d",
            "managedFields": [{ "manager": "kix", "fieldsV1": { "f:data": keys("f:") } }],
        },
        "data": keys("").into_iter().map(|(k, _)| (k, json!("value"))).collect::<Value>(),
    })
}

/// Reading a `List` parses one item at a time and keeps its text, so it holds
/// little more than the size of the file. The client that serves the objects
/// shares them.
#[tokio::test]
async fn saved_objects_take_about_the_memory_of_their_text() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("cluster.json");
    let items: Vec<Value> = (0..2000).map(config_map).collect();
    let text = json!({ "apiVersion": "v1", "items": items, "kind": "List" }).to_string();
    drop(items);
    std::fs::write(&path, &text).unwrap();
    let size = text.len();
    drop(text);

    let (saved, peak) = peak_during(|| SavedObjects::read(&[path]).unwrap());
    assert!(
        peak < size * 2,
        "reading {size} bytes of objects held {peak} bytes"
    );
    let (_client, peak) = peak_during(|| saved.client());
    assert!(
        peak < size / 4,
        "serving {size} bytes of objects took {peak} more bytes"
    );
}
