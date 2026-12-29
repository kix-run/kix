+++
kind = "fixed"
cli = ["kix self install", "kix upgrade"]
+++

When kix.run answers a download with a 5xx error, or the connection breaks, Kix asks up to three more times before it stops with an error. Before, it stopped at the first such answer. The install script also asks again after a 5xx error.
