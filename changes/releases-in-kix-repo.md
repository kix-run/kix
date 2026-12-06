+++
kind = "changed"
+++
Existing Kix installations and projects need no changes. If a script downloads new releases directly from `kix-run/kix-releases` (such as the install command in the Kix 0.7 documentation), update it to use `https://kix.run/install`, `https://kix.run/download/`, or `https://github.com/kix-run/kix/releases` before 2027-06-06. Kix now publishes releases in `kix-run/kix`, and `kix.run/download/` redirects there for the install script, automatic version installs, `kix self install`, `kix self upgrade`, and `kix upgrade`. Every release from Kix 0.5.0 onward is in `kix-run/kix` with the same files and signatures. `kix-run/kix-releases` keeps its existing releases and receives a copy of each new release until 2027-06-06.
