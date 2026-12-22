+++
kind = "changed"
packages = ["experimental/vaultwarden"]
+++
Vaultwarden 1.38.0 in `vaultwarden` changes the defaults of two settings. `ENFORCE_SINGLE_ORG_WITH_RESET_PW_POLICY` is now `true`, so an organization must turn on the Single organization policy before it can turn on or edit the account recovery policy, and cannot turn Single organization off while account recovery is on. An account recovery policy that is already on stays on. To keep the old behavior, set `env.ENFORCE_SINGLE_ORG_WITH_RESET_PW_POLICY = "false"`. `ICON_REDIRECT_CODE` is now `307` instead of `302`, because the Bitwarden Android app does not follow a 302 for icons. It has an effect only when `ICON_SERVICE` is set to an external icon service.
