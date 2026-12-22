//! HTTPS to an address that was already checked. `HttpsURLConnection` would look
//! the name up a second time and could end up somewhere else.
use super::platform::invalid;
use crate::sync::{http, Outgoing, Permit};
use jni::{
    errors::Result as JniResult,
    objects::{JObject, JValue},
    JNIEnv,
};
use std::{
    net::IpAddr,
    time::{Duration, Instant},
};

/// A name with more addresses than this has had its chance.
const TRIES: usize = 8;
/// An answer whose status has not come by then is none.
const MAX_HEAD: usize = 16 * 1024;

/// `None` if `permit` refuses once the connection stands. Nothing of the
/// request has left then.
pub(super) fn send(
    env: &mut JNIEnv,
    request: &Outgoing,
    addresses: &[IpAddr],
    permit: Permit,
) -> JniResult<Option<u16>> {
    if request.url.scheme() != "https" {
        return Err(invalid());
    }
    let head = http::head(request).map_err(|_| invalid())?;
    let host = request.url.host_str().ok_or_else(invalid)?;
    let host = host.trim_start_matches('[').trim_end_matches(']');
    let port = request.url.port_or_known_default().ok_or_else(invalid)?;
    let limit = Duration::from_secs(request.seconds.into());

    let name = env.new_string(host)?.into();
    let plain = dial(env, &name, addresses, port, limit)?;
    let answer = secure(env, &plain, &name, port, limit).and_then(|socket| {
        if !permit() {
            return Ok(None);
        }
        write(env, &socket, &[head.as_bytes(), request.body])?;
        status(env, &socket, limit).map(Some)
    });
    if answer.is_err() {
        env.exception_clear()?;
    }
    env.call_method(plain, "close", "()V", &[])?;
    answer
}

/// The first of these addresses that answers. Never asks the resolver.
fn dial<'a>(
    env: &mut JNIEnv<'a>,
    name: &JObject,
    addresses: &[IpAddr],
    port: u16,
    limit: Duration,
) -> JniResult<JObject<'a>> {
    let end = Instant::now() + limit;
    let count = addresses.len().min(TRIES);
    for (i, ip) in addresses[..count].iter().enumerate() {
        let left = end.saturating_duration_since(Instant::now());
        let wait = millis(left / (count - i) as u32);
        let bytes = match ip {
            IpAddr::V4(v4) => env.byte_array_from_slice(&v4.octets())?,
            IpAddr::V6(v6) => env.byte_array_from_slice(&v6.octets())?,
        };
        let address = env
            .call_static_method(
                "java/net/InetAddress",
                "getByAddress",
                "(Ljava/lang/String;[B)Ljava/net/InetAddress;",
                &[name.into(), (&bytes).into()],
            )?
            .l()?;
        let target = env.new_object(
            "java/net/InetSocketAddress",
            "(Ljava/net/InetAddress;I)V",
            &[(&address).into(), JValue::Int(port.into())],
        )?;
        // A proxy would look the name up itself.
        let direct = env
            .get_static_field("java/net/Proxy", "NO_PROXY", "Ljava/net/Proxy;")?
            .l()?;
        let socket = env.new_object(
            "java/net/Socket",
            "(Ljava/net/Proxy;)V",
            &[(&direct).into()],
        )?;
        let connected = env.call_method(
            &socket,
            "connect",
            "(Ljava/net/SocketAddress;I)V",
            &[(&target).into(), wait],
        );
        if connected.is_ok() {
            return Ok(socket);
        }
        env.exception_clear()?;
        env.call_method(socket, "close", "()V", &[])?;
    }
    Err(invalid())
}

/// TLS for the name, not for the address: it is what the server is asked for
/// and what its certificate has to carry.
fn secure<'a>(
    env: &mut JNIEnv<'a>,
    plain: &JObject,
    name: &JObject,
    port: u16,
    limit: Duration,
) -> JniResult<JObject<'a>> {
    const HTTPS: &str = "javax/net/ssl/HttpsURLConnection";
    env.call_method(plain, "setSoTimeout", "(I)V", &[millis(limit)])?;
    let factory = env
        .call_static_method(
            HTTPS,
            "getDefaultSSLSocketFactory",
            "()Ljavax/net/ssl/SSLSocketFactory;",
            &[],
        )?
        .l()?;
    let socket = env
        .call_method(
            factory,
            "createSocket",
            "(Ljava/net/Socket;Ljava/lang/String;IZ)Ljava/net/Socket;",
            &[
                plain.into(),
                name.into(),
                JValue::Int(port.into()),
                JValue::Bool(1),
            ],
        )?
        .l()?;
    let parameters = env
        .call_method(
            &socket,
            "getSSLParameters",
            "()Ljavax/net/ssl/SSLParameters;",
            &[],
        )?
        .l()?;
    let https = env.new_string("HTTPS")?;
    env.call_method(
        &parameters,
        "setEndpointIdentificationAlgorithm",
        "(Ljava/lang/String;)V",
        &[(&https).into()],
    )?;
    env.call_method(
        &socket,
        "setSSLParameters",
        "(Ljavax/net/ssl/SSLParameters;)V",
        &[(&parameters).into()],
    )?;
    env.call_method(&socket, "startHandshake", "()V", &[])?;
    let session = env
        .call_method(&socket, "getSession", "()Ljavax/net/ssl/SSLSession;", &[])?
        .l()?;
    let verifier = env
        .call_static_method(
            HTTPS,
            "getDefaultHostnameVerifier",
            "()Ljavax/net/ssl/HostnameVerifier;",
            &[],
        )?
        .l()?;
    let genuine = env
        .call_method(
            verifier,
            "verify",
            "(Ljava/lang/String;Ljavax/net/ssl/SSLSession;)Z",
            &[name.into(), (&session).into()],
        )?
        .z()?;
    if genuine {
        Ok(socket)
    } else {
        Err(invalid())
    }
}

fn write(env: &mut JNIEnv, socket: &JObject, parts: &[&[u8]]) -> JniResult<()> {
    let bytes = env.byte_array_from_slice(&parts.concat())?;
    let out = env
        .call_method(socket, "getOutputStream", "()Ljava/io/OutputStream;", &[])?
        .l()?;
    env.call_method(&out, "write", "([B)V", &[(&bytes).into()])?;
    env.call_method(out, "flush", "()V", &[])?;
    Ok(())
}

fn status(env: &mut JNIEnv, socket: &JObject, limit: Duration) -> JniResult<u16> {
    let end = Instant::now() + limit;
    let input = env
        .call_method(socket, "getInputStream", "()Ljava/io/InputStream;", &[])?
        .l()?;
    let mut buffer = [0i8; 1024];
    let array = env.new_byte_array(buffer.len() as i32)?;
    let mut answer = Vec::new();
    loop {
        if let Some(status) = http::status(&answer).map_err(|_| invalid())? {
            return Ok(status);
        }
        let left = end.saturating_duration_since(Instant::now());
        if left.is_zero() || answer.len() >= MAX_HEAD {
            return Err(invalid());
        }
        env.call_method(socket, "setSoTimeout", "(I)V", &[millis(left)])?;
        let n = env
            .call_method(&input, "read", "([B)I", &[(&array).into()])?
            .i()?;
        let count = usize::try_from(n).map_err(|_| invalid())?;
        let part = buffer.get_mut(..count).ok_or_else(invalid)?;
        env.get_byte_array_region(&array, 0, part)?;
        answer.extend(part.iter().map(|b| *b as u8));
    }
}

/// Never 0, which would wait forever.
fn millis(limit: Duration) -> JValue<'static, 'static> {
    JValue::Int(limit.as_millis().clamp(1, i32::MAX as u128) as i32)
}
