mod platform;

use super::{sync, Request, Result, Tell};
use jni::objects::{JObject, JShortArray, JString};
use jni::sys::{jint, jstring};
use jni::JNIEnv;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tell_core::asr::{stuck_decoders, AsrEngine, SherpaConfig, SherpaOnnxEngine, Watchdog};
use zeroize::Zeroizing;

#[derive(Default)]
struct Runtime {
    tell: Option<Tell>,
    model: Option<Watchdog>,
}

static RUNTIME: Mutex<Runtime> = Mutex::new(Runtime {
    tell: None,
    model: None,
});

fn model<'a>(slot: &'a mut Option<Watchdog>, dir: &Path) -> Result<&'a dyn AsrEngine> {
    if stuck_decoders() > 0 {
        return Err("asr");
    }
    if slot.as_ref().is_none_or(Watchdog::hung) {
        *slot = None;
        let mut cfg = SherpaConfig::new(dir);
        cfg.num_threads = 2;
        let engine = SherpaOnnxEngine::new(&cfg).map_err(|_| "model")?;
        *slot = Some(Watchdog::new(Arc::new(engine), Duration::from_secs(60)));
    }
    Ok(slot.as_ref().ok_or("model")?)
}

fn boundary<T: Default>(env: &mut JNIEnv, op: impl FnOnce(&mut JNIEnv) -> Result<T>) -> T {
    match catch_unwind(AssertUnwindSafe(|| op(env))).unwrap_or(Err("native")) {
        Ok(value) => value,
        Err(code) => {
            let _ = env.throw_new("java/lang/IllegalStateException", code);
            T::default()
        }
    }
}

#[no_mangle]
pub extern "system" fn Java_app_usetell_tell_Native_call(
    mut env: JNIEnv,
    _: JObject,
    home: JString,
    command: JString,
) -> jstring {
    dispatch(&mut env, home, command, Api::All)
}

#[no_mangle]
pub extern "system" fn Java_app_usetell_tell_Native_meeting(
    mut env: JNIEnv,
    _: JObject,
    home: JString,
    command: JString,
) -> jstring {
    dispatch(&mut env, home, command, Api::Meeting)
}

#[no_mangle]
pub extern "system" fn Java_app_usetell_tell_Native_sync(
    mut env: JNIEnv,
    _: JObject,
    home: JString,
    command: JString,
) -> jstring {
    dispatch(&mut env, home, command, Api::Sync)
}

enum Api {
    All,
    Meeting,
    Sync,
}

fn dispatch(env: &mut JNIEnv, home: JString, command: JString, api: Api) -> jstring {
    boundary(env, |env| {
        let home: String = env.get_string(&home).map_err(|_| "path")?.into();
        let command: Zeroizing<String> =
            Zeroizing::new(env.get_string(&command).map_err(|_| "request")?.into());
        #[derive(serde::Deserialize)]
        struct Operation {
            op: String,
        }
        let Operation { op } = serde_json::from_str(&command).map_err(|_| "request")?;
        if matches!(api, Api::Meeting) && !op.starts_with("meeting")
            || matches!(api, Api::Sync) && !op.starts_with("sync")
        {
            return Err("request");
        }
        let mut runtime = RUNTIME.lock().map_err(|_| "native")?;
        let Runtime { tell, model: slot } = &mut *runtime;
        if tell.is_none() {
            *tell = Some(Tell::open(Path::new(&home))?);
        }
        let tell = tell.as_mut().ok_or("storage")?;
        if tell.home != Path::new(&home) {
            return Err("path");
        }
        let result = if op.starts_with("sync") {
            // A relay timeout must never stall Native.write on the recorder mutex.
            drop(runtime);
            sync::command(Path::new(&home), &command, &mut platform::Android(env))?
        } else {
            let request: Request = serde_json::from_str(&command).map_err(|_| "request")?;
            tell.request(request, |dir| model(slot, dir))?
        };
        let response = Zeroizing::new(result.to_string());
        Ok(env
            .new_string(response.as_str())
            .map_err(|_| "response")?
            .into_raw())
    })
}

#[no_mangle]
pub extern "system" fn Java_app_usetell_tell_Native_unloadModel(mut env: JNIEnv, _: JObject) {
    boundary(&mut env, |_| {
        // Idle cleanup must also work after a failed native call.
        let model = RUNTIME
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .model
            .take();
        drop(model);
        Ok(())
    })
}

#[no_mangle]
pub extern "system" fn Java_app_usetell_tell_Native_write(
    mut env: JNIEnv,
    _: JObject,
    id: JString,
    block: JShortArray,
    count: jint,
) {
    boundary(&mut env, |env| {
        let id: String = env.get_string(&id).map_err(|_| "session")?.into();
        let mut pcm = [0i16; 2048];
        let samples = pcm.get_mut(..count as usize).ok_or("pcm")?;
        if block.is_null() || count > env.get_array_length(&block).map_err(|_| "pcm")? {
            return Err("pcm");
        }
        env.get_short_array_region(&block, 0, samples)
            .map_err(|_| "pcm")?;
        let mut runtime = RUNTIME.lock().map_err(|_| "native")?;
        runtime.tell.as_mut().ok_or("session")?.append(&id, samples)
    })
}
