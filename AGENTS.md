# AGENTS.md

## Tests

* When a test needs a server response that existing endpoints don't provide, add an endpoint to the httpbin Rack app in `test/support/httpbin.rb` (served by Puma at `$httpbin`) instead of starting a new `TCPServer`. Puma listens on both `127.0.0.1` and `::1`, and passes through bodies that don't match their `Content-Length`.
* Start a separate server only when Puma can't produce what the test needs, such as a TLS connection, a response with both `Content-Length` and `Transfer-Encoding` (Puma drops `Content-Length`), or nothing listening on one of the loopback addresses. Reuse the existing helpers for these (`with_raw_server` and `with_tls_server` in `test/net_http_test.rb`).
