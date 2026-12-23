//! Mac Studio renders and Bakuage service deliveries share the same analysis and publication path.
use super::*;
use crate::control::ProcessingControl;
use serde_json::{json, Value};
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

pub fn runtime() -> Option<PathBuf> {
    if let Some(root) = std::env::var_os("AUDIOMASTER_RUNTIME") {
        return Some(root.into());
    }
    let exe = std::env::current_exe().ok()?;
    let adjacent = exe.parent()?.parent()?;
    if adjacent.join("server/hdemucs.pt").is_file() {
        return Some(adjacent.into());
    }
    let installed = PathBuf::from("/Applications/AudioMaster.app/Contents/Resources/studio");
    installed.join("server/hdemucs.pt").is_file().then_some(installed)
}

pub fn worker() -> Result<tokio::process::Command> {
    let root = runtime().context("Install the macOS Studio DMG to use the bundled engines")?;
    let mut cmd = tokio::process::Command::new(root.join("python/bin/python3"));
    let mut paths = vec![root.join("bin")];
    paths.extend(std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()));
    cmd.env("PATH", std::env::join_paths(paths)?);
    cmd.args(["-I", "-B", "-u"]).arg(root.join("server/desktop.py"))
        .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true);
    Ok(cmd)
}

pub async fn execute(payload: Value, control: &ProcessingControl) -> Result<()> {
    let mut child = worker()?.spawn()?;
    let mut input = child.stdin.take().context("Missing worker input")?;
    input.write_all(&serde_json::to_vec(&payload)?).await?;
    drop(input);
    let mut lines = BufReader::new(child.stdout.take().context("Missing worker output")?).lines();
    let errors = child.stderr.take().context("Missing worker diagnostics")?;
    let log = tokio::spawn(async move {
        let mut lines = BufReader::new(errors).lines();
        let mut last = String::new();
        while let Ok(Some(line)) = lines.next_line().await {
            last = line;
        }
        last
    });
    let mut eof = false;
    let status = loop {
        tokio::select! {
            status = child.wait() => break status?,
            line = lines.next_line(), if !eof => match line? {
                Some(message) => control.report("mastering", 0.45, 0, None, message),
                None => eof = true,
            },
            _ = tokio::time::sleep(std::time::Duration::from_millis(200)) => {
                if control.is_cancelled() {
                    #[cfg(unix)]
                    if let Some(pid) = child.id() {
                        let _ = tokio::process::Command::new("/bin/kill").arg("-TERM").arg(pid.to_string()).status().await;
                    }
                    let _ = tokio::time::timeout(std::time::Duration::from_secs(12), child.wait()).await;
                    control.check_cancelled()?;
                }
            }
        }
    };
    let last = log.await?;
    control.check_cancelled()?;
    anyhow::ensure!(status.success(), "Studio worker failed: {last}");
    Ok(())
}

pub async fn render(job: &MasteringJob, config: &Config, control: ProcessingControl,
                    overwrite: bool, mode: &str, settings: &Value) -> Result<MasteringResult> {
    validate_input(&job.input_path)?;
    let mut output = job.resolved_output_path(config);
    if job.output_path.is_none() && settings["output_format"] == "aac" {
        output.set_extension("aac");
    }
    let extension = output.extension().and_then(|s| s.to_str()).unwrap_or("");
    let requested = if mode == "studio" { "wav" } else { settings["output_format"].as_str().unwrap_or("") };
    anyhow::ensure!(extension == requested && matches!(extension, "wav" | "mp3" | "aac"),
                    "Choose an output matching the render format");
    for path in std::iter::once(&job.input_path).chain(job.reference_path.iter()) {
        validate_input(path)?;
        if output.exists() {
            anyhow::ensure!(output.canonicalize()? != path.canonicalize()?, "Choose a separate output file");
        }
    }
    anyhow::ensure!(overwrite || !output.exists(), "Output already exists; explicit overwrite confirmation is required: {}", output.display());
    let stage = temporary_output_path(&output, extension);
    let _cleanup = TemporaryArtifact::new(stage.clone());
    control.report("analysis", 0.05, 0, None, "Analyzing source");
    let pre = analysis::analyze_file(&job.input_path).await?;
    control.check_cancelled()?;
    execute(json!({"mode":mode,"source":job.input_path,"output":stage,
                   "reference":job.reference_path,"settings":settings}), &control).await?;
    control.report("verifying", 0.9, 0, None, "Measuring delivered audio");
    let mut post = analysis::analyze_file(&stage).await?;
    let target = if mode == "studio" { settings["target"].as_f64() }
        else if settings["target_loudness_mode"] == "loudness" { settings["target_loudness"].as_f64() }
        else { None };
    let mut warnings = Vec::new();
    verify_delivery(&post, target.unwrap_or(post.lufs_integrated), None, &mut warnings)?;
    control.check_cancelled()?;
    if overwrite {
        std::fs::rename(&stage, &output)?;
    } else {
        std::fs::hard_link(&stage, &output).context("Could not publish new master")?;
    }
    post.metadata.path = output.clone();
    control.report("complete", 1.0, 0, None, "Mastering complete");
    Ok(MasteringResult { output_path: output, backend_used: if mode == "studio" { "native".into() } else { mode.into() },
        pre_analysis: Some(pre), post_analysis: Some(post), params_applied: None, warnings })
}
