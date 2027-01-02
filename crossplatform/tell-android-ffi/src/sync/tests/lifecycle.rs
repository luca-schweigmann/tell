use super::*;

#[derive(Debug, Clone, Copy)]
enum Step {
    Audio,
    Mark,
    Pause,
    Resume,
    Restart,
    Dictate,
    Offline,
    Replay,
    Stop,
    Finalize,
}

fn exercise(profile: &str, steps: &[Step]) -> Result<()> {
    use Step::*;
    let locked = profile != "Privat";
    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let id = phone.local(json!({"op":"meetingStart", "consent":"chat", "privacy_profile":profile}))
        ["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let file = phone.home().join(format!("data/meetings/{id}.pcm"));
    let engine = MockAsr::text("local test");
    let mut state = "recording";
    let mut pcm = Vec::new();
    let mut marks = Vec::new();
    // Samples between two pauses. Each part is recognized once and on its own.
    let mut parts = vec![0];
    for &step in steps {
        let mut command = |op: &str| {
            let cmd = serde_json::from_value(json!({"op":op,"id":id})).unwrap();
            phone.tell.request(cmd, |_| Ok(&engine))
        };
        match step {
            Audio if state == "recording" => {
                let value = 2000 + (pcm.len() / 3200) as i16;
                phone.tell.append(&id, &[value; 1600])?;
                pcm.extend(value.to_le_bytes().repeat(1600));
                *parts.last_mut().unwrap() += 1600;
            }
            Mark if state == "recording" => {
                command("meetingMark")?;
                marks.push(pcm.len() as f64 / 32000.);
            }
            Pause if state == "recording" => {
                command("meetingPause")?;
                if parts.last() != Some(&0) {
                    parts.push(0);
                }
                state = "paused";
            }
            Resume if matches!(state, "paused" | "interrupted" | "stopped") => {
                command("meetingResume")?;
                state = "recording";
            }
            Restart => {
                phone.tell = Tell::open(phone.home())?;
                if state == "recording" {
                    state = "interrupted";
                }
            }
            Dictate if state == "recording" => {
                let begin = serde_json::from_value(json!({"op":"begin"})).unwrap();
                if phone.tell.request(begin, |_| unreachable!()) != Err("busy") {
                    return Err("dictation");
                }
                let seal = serde_json::from_value(json!({"op":"seal","id":id,"interrupted":false}))
                    .unwrap();
                if phone.tell.request(seal, |_| unreachable!()) != Err("session") {
                    return Err("seal");
                }
            }
            Offline => {
                vault.server().status = Some(503);
                if phone.run().is_ok() {
                    return Err("offline");
                }
            }
            Replay => {
                vault.server().status = None;
                if phone.run()?["uploaded"] != 0 && locked {
                    return Err("upload");
                }
            }
            Stop if state != "complete" => {
                command("meetingStop")?;
                state = "stopped";
            }
            Finalize if matches!(state, "stopped" | "complete") && !pcm.is_empty() => {
                command("meetingTranscribe")?;
                state = "complete";
            }
            _ => {}
        }
        let detail = phone.local(json!({"op":"meetingDetail","id":id}));
        if detail["status"] != state {
            return Err("state");
        }
        if detail["duration_sec"] != pcm.len() as f64 / 32000. || fs::read(&file).unwrap() != pcm {
            return Err("audio");
        }
        let actual: Vec<_> = detail["markers"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["t"].as_f64().unwrap())
            .collect();
        if actual != marks {
            return Err("markers");
        }
        if state == "complete" {
            let expected: Vec<_> = parts.iter().copied().filter(|&n| n > 0).collect();
            if detail["segments"][0]["text"] != "local test" || engine.calls() != expected {
                return Err("finalization");
            }
        }
        if detail["local_only"] != locked
            || (locked && (!phone.export().is_empty() || !vault.server().uploads.is_empty()))
            || (!locked && state == "complete" && phone.export().is_empty() && vault.server().uploads.is_empty())
        {
            return Err("privacy");
        }
    }
    Ok(())
}

#[test]
fn protected_meeting_lifecycle() {
    use Step::*;
    let choices = [
        Audio, Audio, Mark, Pause, Resume, Restart, Dictate, Offline, Replay, Stop, Finalize,
    ];
    for seed in 1..=25u64 {
        let profile = if seed == 25 { "Privat" } else { ["Lokal", "POINT", "Kunde"][seed as usize % 3] };
        let mut rng = seed;
        let mut steps = vec![Audio, Mark, Dictate, Restart, Resume, Audio];
        for _ in 0..24 {
            rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1);
            steps.push(choices[(rng >> 32) as usize % choices.len()]);
        }
        steps.extend([Stop, Finalize, Offline, Restart, Replay, Finalize, Replay]);
        if let Err(failure) = exercise(profile, &steps) {
            for index in (0..steps.len()).rev() {
                let mut shorter = steps.clone();
                shorter.remove(index);
                if exercise(profile, &shorter) == Err(failure) {
                    steps = shorter;
                }
            }
            panic!("seed {seed}, {profile}, {failure}: {steps:?}");
        }
    }
}

/// A real process boundary: no Drop, meetingStop, recorder flush or in-memory session.
#[cfg(unix)]
#[test]
fn killed_recorder_recovers_locked_pcm() {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::process::ExitStatusExt;
    use std::process::{Command, Stdio};

    const HOME: &str = "TELL_TEST_KILLED_RECORDER_HOME";
    if let Some(home) = std::env::var_os(HOME) {
        let mut tell = Tell::open(Path::new(&home)).unwrap();
        let start = json!({"op":"meetingStart", "consent":"chat", "privacy_profile":"POINT"});
        let meeting = tell
            .request(serde_json::from_value(start).unwrap(), |_| unreachable!())
            .unwrap();
        let id = meeting["id"].as_str().unwrap();
        tell.append(id, &[1000; 16000]).unwrap();
        let mark = json!({"op":"meetingMark", "id":id});
        tell.request(serde_json::from_value(mark).unwrap(), |_| unreachable!())
            .unwrap();
        tell.append(id, &[2000; 320]).unwrap();
        println!("\nready={id}");
        std::io::stdout().flush().unwrap();
        // The parent kills this process here. A disconnected parent closes the pipe.
        std::io::stdin().read_line(&mut String::new()).unwrap();
        return;
    }

    let vault = Vault::new();
    let mut phone = Phone::paired(&vault);
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "sync::tests::lifecycle::killed_recorder_recovers_locked_pcm",
            "--nocapture",
        ])
        .env(HOME, phone.home())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let id = BufReader::new(child.stdout.take().unwrap())
        .lines()
        .find_map(|line| line.unwrap().strip_prefix("ready=").map(str::to_owned))
        .expect("recorder did not reach the crash point");
    child.kill().unwrap();
    assert_eq!(child.wait().unwrap().signal(), Some(9));

    let path = phone.home().join(format!("data/meetings/{id}.pcm"));
    let mut expected = 1000i16.to_le_bytes().repeat(16000);
    expected.extend(2000i16.to_le_bytes().repeat(320));
    for _ in 0..2 {
        phone.tell = Tell::open(phone.home()).unwrap();
        let detail = phone.local(json!({"op":"meetingDetail","id":id}));
        assert_eq!(detail["status"], "interrupted");
        assert_eq!(detail["duration_sec"], 1.02);
        assert_eq!(detail["markers"][0]["t"], 1.0);
        assert_eq!(detail["local_only"], true);
        assert_eq!(fs::read(&path).unwrap(), expected);
        assert_eq!(phone.run().unwrap()["uploaded"], 0);
        assert!(phone.export().is_empty() && vault.server().uploads.is_empty());
    }
}
