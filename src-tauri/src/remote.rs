use mastering_core::pipeline::custom;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Child;
use tokio::sync::Mutex;

static BRIDGE: Mutex<Option<(Child, String)>> = Mutex::const_new(None);

#[tauri::command]
pub async fn remote_bridge(action: String, folders: Option<Value>) -> Result<String, String> {
    let mut state = BRIDGE.lock().await;
    if let Some((child, _)) = state.as_mut() {
        if child.try_wait().map_err(|e| e.to_string())?.is_some() {
            *state = None;
        }
    }
    if action == "stop" {
        if let Some((mut child, _)) = state.take() {
            drop(child.stdin.take());
            let _ = tokio::time::timeout(std::time::Duration::from_secs(8), child.wait()).await;
        }
        return Ok(String::new());
    }
    if let Some((_, code)) = state.as_ref() {
        return Ok(code.clone());
    }
    if action == "status" {
        return Ok(String::new());
    }
    if let Some(paths) = folders {
        custom::execute(json!({"mode":"folders","original":paths["original"],"mastered":paths["mastered"]}),
                        &Default::default()).await.map_err(|e| e.to_string())?;
    }
    if action != "start" {
        return Err("Select Start to enable Remote".into());
    }
    let mut child = custom::worker().map_err(|e| e.to_string())?.arg("--serve")
        .stderr(std::process::Stdio::null()).spawn().map_err(|e| e.to_string())?;
    let mut lines = BufReader::new(child.stdout.take().ok_or("Missing bridge output")?).lines();
    let code = tokio::time::timeout(std::time::Duration::from_secs(15), lines.next_line()).await
        .map_err(|_| "Bridge startup timed out")?.map_err(|e| e.to_string())?
        .filter(|s| s.len() == 6 && s.bytes().all(|b| b.is_ascii_digit()))
        .ok_or("Bridge startup failed. Check port 8765 and Library folder access.")?;
    tokio::spawn(async move { while let Ok(Some(_)) = lines.next_line().await {} });
    *state = Some((child, code.clone()));
    Ok(code)
}
