//! A shareable navigation is deliberately narrower than a valid address.
use std::net::IpAddr;
use url::Host;

pub fn shareable_url(raw: &str) -> bool {
    let Ok(url) = super::web_url(raw) else {
        return false;
    };
    match url.host() {
        Some(Host::Domain(host)) => {
            let name = host.trim_end_matches('.');
            if !name.contains('.')
                || [
                    "localhost",
                    "local",
                    "internal",
                    "home.arpa",
                    "lan",
                    "onion",
                ]
                .iter()
                .any(|suffix| name == *suffix || name.ends_with(&format!(".{suffix}")))
            {
                return false;
            }
        }
        Some(Host::Ipv4(ip)) => {
            if local(IpAddr::V4(ip)) {
                return false;
            }
        }
        Some(Host::Ipv6(ip)) => {
            if local(IpAddr::V6(ip)) {
                return false;
            }
        }
        None => return false,
    }
    let sensitive = |key: &str| {
        let key = key.to_ascii_lowercase().replace(['-', '_', '.', ' '], "");
        matches!(
            key.as_str(),
            "code"
                | "auth"
                | "authorization"
                | "jwt"
                | "key"
                | "pwd"
                | "password"
                | "passcode"
                | "session"
                | "sid"
                | "sessionid"
                | "signature"
                | "sig"
                | "state"
                | "apikey"
                | "credential"
                | "secret"
                | "ticket"
                | "samlresponse"
                | "samlrequest"
        ) || ["token", "signature", "password", "secret", "credential"]
            .iter()
            .any(|suffix| key.ends_with(suffix))
    };
    if url.query_pairs().any(|(key, _)| sensitive(&key)) {
        return false;
    }
    if let Some(anchor) = url.fragment()
        && (anchor.contains('=') || anchor.contains('?') || anchor.len() > 192)
    {
        return false;
    }
    !url.path().split('/').any(|part| {
        matches!(
            part.to_ascii_lowercase().as_str(),
            "reset-password"
                | "reset_password"
                | "password-reset"
                | "magic-link"
                | "oauth"
                | "oauth2"
                | "callback"
        )
    })
}

fn local(addr: IpAddr) -> bool {
    match addr {
        IpAddr::V4(ip) => {
            ip.is_private()
                || ip.is_link_local()
                || ip.is_loopback()
                || ip.is_unspecified()
                || ip.is_multicast()
                || ip.is_broadcast()
                || ip.octets()[0] == 0
                || (ip.octets()[0] == 100 && (64..=127).contains(&ip.octets()[1]))
        }
        IpAddr::V6(ip) => {
            ip.is_unique_local()
                || ip.is_unicast_link_local()
                || ip.is_loopback()
                || ip.is_unspecified()
                || ip.is_multicast()
                || ip.to_ipv4().is_some_and(|v| local(IpAddr::V4(v)))
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn only_public_web_locations_without_known_auth_material() {
        for address in [
            "file:///tmp/document",
            "gargantua://dashboard",
            "https://user:secret@site.test/",
            "https://127.1/a",
            "http://[::ffff:7f00:1]/",
            "http://localhost./",
            "https://printer.local/",
            "https://10.0.0.5/",
            "https://example.org/?access%5Ftoken=x",
            "https://example.org/#id_token=x",
            "https://example.org/?X-Amz-Signature=x",
            "https://example.org/?code=secret",
            "https://example.org/magic-link/invite",
        ] {
            assert!(!super::shareable_url(address), "{address}");
        }
        assert!(super::shareable_url(
            "https://example.org/books?q=Rust#page-4"
        ));
    }
}
