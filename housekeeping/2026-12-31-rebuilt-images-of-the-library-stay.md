# 2026-12-31 · `.github/bump/library_images.py` · The images that the library pins do not move when upstream builds them again under the same tag.

`.github/bump/rebuilt.py` finds new builds of the images in package folders. The images in the library, such as `python:3.13.18-slim` and `registry.k8s.io/kubectl:v1.38.0`, have no package folder, and `library_images.py` compares versions only. They keep the old build until the next version. `library_images.py` could call `rebuilt.check` for each of its images. The pull request it opens already moves all of them together.
