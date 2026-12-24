+++
kind = "fixed"
packages = ["harbor"]
+++
The `harbor` package now says to make `tokenPrivateKey` with `openssl genrsa -traditional 4096`. Without `-traditional`, OpenSSL 3 writes a PKCS #8 key, and Harbor core then answers every `/service/token` request with HTTP 500. If your key starts with `BEGIN PRIVATE KEY`, convert it with `openssl rsa -in key.pem -traditional -out key-rsa.pem`, which keeps the same key, and store the result; a key that starts with `BEGIN RSA PRIVATE KEY` is fine.
