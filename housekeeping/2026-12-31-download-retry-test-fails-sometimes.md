# 2026-12-31 · `cli/kix/src/release/download.rs` · A download retry test fails sometimes.

`release::download::tests::a_server_error_or_a_lost_connection_is_asked_again`
(`cli/kix/src/release/download.rs`) failed once in a full test run on a busy
machine, on 2026-12-31:

```text
called `Result::unwrap()` on an `Err` value: Failed { url: "http://127.0.0.1:34123/a", message: "error decoding response body: request or response body error: error reading a body from connection: end of file before message length reached" }
```

It then passed 40 times in a row by itself. The cause is not known. The test
server gives four answers and the fetcher makes four attempts, and the error
is the one the third answer causes. So the fetcher may have used up an attempt
that the server did not see, or it did not ask again after a cut answer.
