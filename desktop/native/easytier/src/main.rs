use std::io::{self, Write};
use std::sync::{Arc, Mutex};

use tokio::io::{AsyncBufReadExt, BufReader};

use side_lantern_easytier::engine::{EasyTierHelper, EventSink};
use side_lantern_easytier::protocol::{Command, Event};

fn stdout_sink() -> EventSink {
    let lock = Arc::new(Mutex::new(()));
    Arc::new(move |ev: Event| {
        let _guard = lock.lock().unwrap_or_else(|e| e.into_inner());
        if let Ok(mut line) = serde_json::to_string(&ev) {
            line.push('\n');
            let mut stdout = io::stdout().lock();
            let _ = stdout.write_all(line.as_bytes());
            let _ = stdout.flush();
        }
    })
}

#[tokio::main]
async fn main() {
    let sink = stdout_sink();
    let helper = Arc::new(EasyTierHelper::new(sink.clone()));

    let sig_helper = helper.clone();
    tokio::spawn(async move {
        let _ = shutdown_signal().await;
        sig_helper.stop().await;
        std::process::exit(0);
    });

    let stdin = tokio::io::stdin();
    let mut reader = BufReader::new(stdin);
    let mut line = String::new();

    loop {
        line.clear();
        match reader.read_line(&mut line).await {
            Ok(0) => break, // EOF
            Ok(_) => {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                match serde_json::from_str::<Command>(trimmed) {
                    Ok(cmd) => {
                        if helper.handle_command(cmd).await {
                            return;
                        }
                    }
                    Err(err) => {
                        sink(Event::error(format!("invalid command: {err}"), None));
                    }
                }
            }
            Err(err) => {
                eprintln!("easytier stdin read error: {err}");
                break;
            }
        }
    }

    helper.stop().await;
}

#[cfg(unix)]
async fn shutdown_signal() {
    use tokio::signal::unix::{SignalKind, signal};
    let mut sigterm = signal(SignalKind::terminate()).ok();
    tokio::select! {
        _ = tokio::signal::ctrl_c() => {}
        _ = async {
            if let Some(s) = sigterm.as_mut() {
                s.recv().await;
            } else {
                std::future::pending::<()>().await;
            }
        } => {}
    }
}

#[cfg(not(unix))]
async fn shutdown_signal() {
    let _ = tokio::signal::ctrl_c().await;
}
