+++
kind = "fixed"
cli = ["kix self install"]
+++

When `kix self install` cannot unpack a release, the error now gives the reason, such as `No space left on device`. Before, it named only the file that could not be unpacked. The same holds when Kix installs a version by itself.
