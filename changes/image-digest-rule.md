+++
kind = "added"
+++
The new scorecard rule `security.hasImageDigest` reports each image of a container or an image volume without a digest, at level `info`, so `kix check -v` lists it and nothing fails. To require digests, set `scorecard.levels."security.hasImageDigest"` to `error`. The build then fails for an image that only names a tag, which a registry can point at another image later.
