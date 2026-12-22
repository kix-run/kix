+++
kind = "fixed"
packages = ["experimental/cloudflared"]
+++
`cloudflared` can now connect to an HTTPS Service whose only certificate uses ML-DSA, a post-quantum signature algorithm. In 2026.12.1, the TLS handshake with some of these Services failed, such as an ASP.NET Core Kestrel server that uses OpenSSL, and requests through the tunnel got a 502 response.
