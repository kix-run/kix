# 2027-01-02 · `partsOverlays` · An overlay that only adds an order to a part has to build the whole object again.

`requires` and `extraDeps` are arguments of the builder, and nothing adds one to an object that is already built. An overlay therefore calls `scope.mkResource` with the old manifest. That drops what the first builder added: the order it had, and annotations such as `kix.run/readiness` and `kix.run/holds-data`, unless the overlay copies them. Nothing warns about it.
