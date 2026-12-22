use super::pinned;
use crate::{
    sync::{Outgoing, Permit, Platform, MAX_BLOB},
    Result,
};
use jni::{
    errors::{Error, JniError, Result as JniResult},
    objects::{JByteArray, JObject, JValue},
    JNIEnv,
};
use url::Url;
use zeroize::Zeroizing;

const PROVIDER: &str = "AndroidKeyStore";
const ALIAS: &str = "app.usetell.tell.sync.pairing.v1";
const BUILDER: &str = "android/security/keystore/KeyGenParameterSpec$Builder";
const IV_BYTES: usize = 12;
const TAG_BITS: i32 = 128;

pub(super) struct Android<'a, 'local>(pub &'a mut JNIEnv<'local>);

impl Android<'_, '_> {
    fn frame<T>(
        &mut self,
        code: &'static str,
        op: impl FnOnce(&mut JNIEnv) -> JniResult<T>,
    ) -> Result<T> {
        self.0.with_local_frame(48, op).map_err(|_| {
            // Neither Java exception messages nor URLs cross the FFI error boundary.
            let _ = self.0.exception_clear();
            code
        })
    }

    fn connect<T>(
        &mut self,
        url: &Url,
        op: impl FnOnce(&mut JNIEnv, &JObject) -> JniResult<T>,
    ) -> Result<T> {
        if url.scheme() != "https" {
            return Err("pairing");
        }
        self.frame("network", |env| {
            let address = env.new_string(url.as_str())?;
            let url = env.new_object(
                "java/net/URL",
                "(Ljava/lang/String;)V",
                &[(&address).into()],
            )?;
            let conn = env
                .call_method(url, "openConnection", "()Ljava/net/URLConnection;", &[])?
                .l()?;
            if !env.is_instance_of(&conn, "javax/net/ssl/HttpsURLConnection")? {
                return Err(invalid());
            }
            let result = op(env, &conn);
            if result.is_err() {
                env.exception_clear()?;
            }
            env.call_method(conn, "disconnect", "()V", &[])?;
            result
        })
    }
}

impl Platform for Android<'_, '_> {
    fn wrap(&mut self, secret: &[u8]) -> Result<Vec<u8>> {
        self.frame("keystore", |env| crypt(env, secret, true))
    }
    fn unwrap(&mut self, wrapped: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        self.frame("keystore", |env| {
            crypt(env, wrapped, false).map(Zeroizing::new)
        })
    }
    fn request(
        &mut self,
        url: &Url,
        bearer: &str,
        upload: Option<&[u8]>,
        permit: Permit,
    ) -> Result<(u16, Vec<u8>)> {
        self.connect(url, |env, conn| exchange(env, conn, bearer, upload, permit))?
            .ok_or("withheld")
    }

    fn send(&mut self, request: &Outgoing, permit: Permit) -> Result<u16> {
        if let Some(addresses) = request.addresses {
            return self
                .frame("network", |env| {
                    pinned::send(env, request, addresses, permit)
                })?
                .ok_or("withheld");
        }
        self.connect(request.url, |env, conn| {
            prepare(env, conn, request.method, request.seconds)?;
            for (name, value) in request.headers {
                header(env, conn, name, value)?;
            }
            announce(env, conn, request.body)?;
            env.call_method(conn, "connect", "()V", &[])?;
            if !permit() {
                return Ok(None);
            }
            write(env, conn, request.body)?;
            status(env, conn).map(Some)
        })?
        .ok_or("withheld")
    }
}

pub(super) fn invalid() -> Error {
    Error::JniCall(JniError::InvalidArguments)
}

fn keystore_key<'a>(env: &mut JNIEnv<'a>, create: bool) -> JniResult<JObject<'a>> {
    let provider = env.new_string(PROVIDER)?;
    let alias = env.new_string(ALIAS)?;
    let store = env
        .call_static_method(
            "java/security/KeyStore",
            "getInstance",
            "(Ljava/lang/String;)Ljava/security/KeyStore;",
            &[(&provider).into()],
        )?
        .l()?;
    env.call_method(
        &store,
        "load",
        "(Ljava/security/KeyStore$LoadStoreParameter;)V",
        &[(&JObject::null()).into()],
    )?;
    let key = env
        .call_method(
            store,
            "getKey",
            "(Ljava/lang/String;[C)Ljava/security/Key;",
            &[(&alias).into(), (&JObject::null()).into()],
        )?
        .l()?;
    if !key.is_null() {
        return Ok(key);
    }
    if !create {
        return Err(Error::NullPtr("pairing key"));
    }

    let algorithm = env.new_string("AES")?;
    let generator = env
        .call_static_method(
            "javax/crypto/KeyGenerator",
            "getInstance",
            "(Ljava/lang/String;Ljava/lang/String;)Ljavax/crypto/KeyGenerator;",
            &[(&algorithm).into(), (&provider).into()],
        )?
        .l()?;
    // KeyProperties.PURPOSE_ENCRYPT | PURPOSE_DECRYPT
    let builder = env.new_object(
        BUILDER,
        "(Ljava/lang/String;I)V",
        &[(&alias).into(), JValue::Int(3)],
    )?;
    env.call_method(
        &builder,
        "setKeySize",
        format!("(I)L{BUILDER};"),
        &[JValue::Int(256)],
    )?;
    for (setter, value) in [
        ("setBlockModes", "GCM"),
        ("setEncryptionPaddings", "NoPadding"),
    ] {
        let value = env.new_string(value)?;
        let array = env.new_object_array(1, "java/lang/String", &value)?;
        env.call_method(
            &builder,
            setter,
            format!("([Ljava/lang/String;)L{BUILDER};"),
            &[(&array).into()],
        )?;
    }
    let spec = env
        .call_method(
            builder,
            "build",
            "()Landroid/security/keystore/KeyGenParameterSpec;",
            &[],
        )?
        .l()?;
    env.call_method(
        &generator,
        "init",
        "(Ljava/security/spec/AlgorithmParameterSpec;)V",
        &[(&spec).into()],
    )?;
    env.call_method(generator, "generateKey", "()Ljavax/crypto/SecretKey;", &[])?
        .l()
}

fn crypt(env: &mut JNIEnv, bytes: &[u8], encrypt: bool) -> JniResult<Vec<u8>> {
    let key = keystore_key(env, encrypt)?;
    let mode = env.new_string("AES/GCM/NoPadding")?;
    let cipher = env
        .call_static_method(
            "javax/crypto/Cipher",
            "getInstance",
            "(Ljava/lang/String;)Ljavax/crypto/Cipher;",
            &[(&mode).into()],
        )?
        .l()?;
    let data = if encrypt {
        // Keystore generates the IV. Caller-provided encryption IVs are disabled.
        env.call_method(
            &cipher,
            "init",
            "(ILjava/security/Key;)V",
            &[JValue::Int(1), (&key).into()],
        )?;
        bytes
    } else {
        if bytes.len() < IV_BYTES + TAG_BITS as usize / 8 {
            return Err(invalid());
        }
        let (iv, encrypted) = bytes.split_at(IV_BYTES);
        let iv = env.byte_array_from_slice(iv)?;
        let spec = env.new_object(
            "javax/crypto/spec/GCMParameterSpec",
            "(I[B)V",
            &[JValue::Int(TAG_BITS), (&iv).into()],
        )?;
        env.call_method(
            &cipher,
            "init",
            "(ILjava/security/Key;Ljava/security/spec/AlgorithmParameterSpec;)V",
            &[JValue::Int(2), (&key).into(), (&spec).into()],
        )?;
        encrypted
    };
    let aad = env.byte_array_from_slice(ALIAS.as_bytes())?;
    env.call_method(&cipher, "updateAAD", "([B)V", &[(&aad).into()])?;
    let input = env.byte_array_from_slice(data)?;
    let result = env.call_method(&cipher, "doFinal", "([B)[B", &[(&input).into()]);
    if encrypt {
        if result.is_err() {
            env.exception_clear()?;
        }
        env.set_byte_array_region(&input, 0, &vec![0; data.len()])?;
    }
    let output = JByteArray::from(result?.l()?);
    let bytes = env.convert_byte_array(&output)?;
    if encrypt {
        let iv = JByteArray::from(env.call_method(cipher, "getIV", "()[B", &[])?.l()?);
        let mut wrapped = env.convert_byte_array(&iv)?;
        if wrapped.len() != IV_BYTES || bytes.len() != data.len() + TAG_BITS as usize / 8 {
            return Err(invalid());
        }
        wrapped.extend(bytes);
        Ok(wrapped)
    } else {
        env.set_byte_array_region(&output, 0, &vec![0; bytes.len()])?;
        Ok(bytes)
    }
}

fn header(env: &mut JNIEnv, conn: &JObject, name: &str, value: &str) -> JniResult<()> {
    let name = env.new_string(name)?;
    let value = env.new_string(value)?;
    env.call_method(
        conn,
        "setRequestProperty",
        "(Ljava/lang/String;Ljava/lang/String;)V",
        &[(&name).into(), (&value).into()],
    )?;
    Ok(())
}

fn prepare(env: &mut JNIEnv, conn: &JObject, method: &str, seconds: u32) -> JniResult<()> {
    for method in ["setInstanceFollowRedirects", "setUseCaches"] {
        env.call_method(conn, method, "(Z)V", &[JValue::Bool(0)])?;
    }
    for method in ["setConnectTimeout", "setReadTimeout"] {
        let limit = JValue::Int(seconds as i32 * 1000);
        env.call_method(conn, method, "(I)V", &[limit])?;
    }
    let method = env.new_string(method)?;
    let method = (&method).into();
    env.call_method(conn, "setRequestMethod", "(Ljava/lang/String;)V", &[method])?;
    Ok(())
}

/// A fixed length also keeps the platform from repeating the request by itself.
fn announce(env: &mut JNIEnv, conn: &JObject, body: &[u8]) -> JniResult<()> {
    env.call_method(conn, "setDoOutput", "(Z)V", &[JValue::Bool(1)])?;
    let length = JValue::Int(body.len() as i32);
    env.call_method(conn, "setFixedLengthStreamingMode", "(I)V", &[length])?;
    Ok(())
}

fn write(env: &mut JNIEnv, conn: &JObject, body: &[u8]) -> JniResult<()> {
    let body = env.byte_array_from_slice(body)?;
    let out = env
        .call_method(conn, "getOutputStream", "()Ljava/io/OutputStream;", &[])?
        .l()?;
    env.call_method(&out, "write", "([B)V", &[(&body).into()])?;
    env.call_method(out, "close", "()V", &[])?;
    Ok(())
}

fn status(env: &mut JNIEnv, conn: &JObject) -> JniResult<u16> {
    let status = env.call_method(conn, "getResponseCode", "()I", &[])?.i()?;
    u16::try_from(status).map_err(|_| invalid())
}

fn exchange(
    env: &mut JNIEnv,
    conn: &JObject,
    bearer: &str,
    upload: Option<&[u8]>,
    permit: Permit,
) -> JniResult<Option<(u16, Vec<u8>)>> {
    let method = if upload.is_some() { "PUT" } else { "GET" };
    prepare(env, conn, method, 30)?;
    header(
        env,
        conn,
        "Authorization",
        &Zeroizing::new(format!("Bearer {bearer}")),
    )?;
    if let Some(data) = upload {
        header(env, conn, "Content-Type", "application/octet-stream")?;
        announce(env, conn, data)?;
        env.call_method(conn, "connect", "()V", &[])?;
        if !permit() {
            return Ok(None);
        }
        write(env, conn, data)?;
    }
    let status = status(env, conn)?;
    if !matches!(status, 200 | 201) {
        return Ok(Some((status, vec![])));
    }
    let input = env
        .call_method(conn, "getInputStream", "()Ljava/io/InputStream;", &[])?
        .l()?;
    let mut buffer = [0i8; 16 * 1024];
    let array = env.new_byte_array(buffer.len() as i32)?;
    let mut response = Vec::new();
    loop {
        let n = env
            .call_method(&input, "read", "([B)I", &[(&array).into()])?
            .i()?;
        if n == -1 {
            break;
        }
        let count = usize::try_from(n).map_err(|_| invalid())?;
        if count == 0 || count > buffer.len() || response.len() + count > MAX_BLOB {
            return Err(invalid());
        }
        env.get_byte_array_region(&array, 0, &mut buffer[..count])?;
        response.extend(buffer[..count].iter().map(|b| *b as u8));
    }
    env.call_method(input, "close", "()V", &[])?;
    Ok(Some((status, response)))
}
