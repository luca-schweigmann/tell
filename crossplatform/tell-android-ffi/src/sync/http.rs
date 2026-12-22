//! The part of HTTP/1.1 a connection to a checked address needs: one request
//! with a body, one status, no redirects.
use super::Outgoing;
use crate::Result;
use std::fmt::Write;

/// Everything before the body. `Host` always names what the user entered.
pub(crate) fn head(request: &Outgoing) -> Result<String> {
    let url = request.url;
    let mut head = format!("{} {}", request.method, url.path());
    if let Some(query) = url.query() {
        let _ = write!(head, "?{query}");
    }
    let _ = write!(
        head,
        " HTTP/1.1\r\nHost: {}",
        url.host_str().ok_or("address")?
    );
    if let Some(port) = url.port() {
        let _ = write!(head, ":{port}");
    }
    head.push_str("\r\n");
    let length = request.body.len().to_string();
    let own = [("Content-Length", length.as_str()), ("Connection", "close")];
    for (name, value) in request.headers.iter().copied().chain(own) {
        if name.chars().chain(value.chars()).any(char::is_control) {
            return Err("network");
        }
        let _ = write!(head, "{name}: {value}\r\n");
    }
    head.push_str("\r\n");
    Ok(head)
}

/// The final status in what has arrived so far. `None` needs more bytes.
pub(crate) fn status(mut answer: &[u8]) -> Result<Option<u16>> {
    loop {
        let Some(end) = answer.windows(2).position(|w| w == b"\r\n") else {
            return Ok(None);
        };
        let line = std::str::from_utf8(&answer[..end.min(12)]).map_err(|_| "network")?;
        let code = line
            .strip_prefix("HTTP/1.")
            .and_then(|rest| rest.strip_prefix(['0', '1']))
            .and_then(|rest| rest.strip_prefix(' '))
            .filter(|code| code.len() == 3 && code.bytes().all(|b| b.is_ascii_digit()))
            .ok_or("network")?;
        if !matches!(answer.get(12), Some(b' ' | b'\r')) {
            return Err("network");
        }
        let code: u16 = code.parse().map_err(|_| "network")?;
        // 1xx only announces the answer.
        if code >= 200 {
            return Ok(Some(code));
        }
        let Some(next) = answer.windows(4).position(|w| w == b"\r\n\r\n") else {
            return Ok(None);
        };
        answer = &answer[next + 4..];
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use url::Url;

    fn request(url: &str, headers: &[(&str, &str)]) -> Result<String> {
        head(&Outgoing {
            method: "POST",
            url: &Url::parse(url).unwrap(),
            headers,
            body: b"{}",
            seconds: 1,
            addresses: None,
        })
    }

    #[test]
    fn the_head_names_the_host_and_not_the_address() {
        assert_eq!(
            request(
                "https://hooks.example.org/a?b=c",
                &[("X-Tell-Event", "ping")]
            )
            .unwrap(),
            "POST /a?b=c HTTP/1.1\r\nHost: hooks.example.org\r\nX-Tell-Event: ping\r\n\
             Content-Length: 2\r\nConnection: close\r\n\r\n"
        );
        for (url, host) in [
            ("https://hooks.example.org:8443", "hooks.example.org:8443"),
            ("https://hooks.example.org:443", "hooks.example.org"),
            ("https://[2606:4700::1]:8443/", "[2606:4700::1]:8443"),
        ] {
            let head = request(url, &[]).unwrap();
            assert!(head.starts_with(&format!("POST / HTTP/1.1\r\nHost: {host}\r\n")));
        }
        assert!(request("https://a.example", &[("X", "1\r\nHost: b.example")]).is_err());
    }

    #[test]
    fn the_status_is_read_strictly_and_redirects_are_only_a_status() {
        for (answer, code) in [
            ("HTTP/1.1 204 No Content\r\n", 204),
            ("HTTP/1.0 200\r\n", 200),
            (
                "HTTP/1.1 302 Found\r\nLocation: https://10.0.0.1/\r\n\r\n",
                302,
            ),
            (
                "HTTP/1.1 103 Early\r\nLink: x\r\n\r\nHTTP/1.1 500 No\r\n",
                500,
            ),
        ] {
            assert_eq!(status(answer.as_bytes()), Ok(Some(code)));
            for cut in 0..answer.find("\r\n").unwrap() {
                assert_eq!(status(&answer.as_bytes()[..cut]), Ok(None));
            }
        }
        for broken in [
            "HTTP/2 200\r\n",
            "HTTP/1.1 20\r\n",
            "HTTP/1.1 2000\r\n",
            "HTTP/1.1 +20 OK\r\n",
            "SSH-2.0-x\r\n",
            "\r\n",
        ] {
            assert_eq!(status(broken.as_bytes()), Err("network"), "{broken:?}");
        }
    }
}
