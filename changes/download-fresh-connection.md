+++
kind = "fixed"
+++
Kix no longer wastes a retry when a download fails. After a server error, Kix could ask for the file again on a connection that the server had already closed, so that retry failed without reaching the server. Each request now opens a new connection.
