# clusters/test-library-images.nix: one health check for each runtime and one
# webhook check, so a deploy runs the three images of
# kix/lib/vocab/images/pins.json.
#
# `python` and `curl` are a small web server whose health check asks it for a
# page, with the Python and the shell runtime. cnpg-operator has the webhook
# check. A check that fails stops the deploy.
#
# Kind:   scripts/kind-for-test.sh library-images

{ kix, packages }:

let
  web = runtime: script: {
    meta.version = "test";
    build = [
      (
        {
          self,
          scope,
          kix,
          ...
        }:
        {
          root = self.svc;
          deployment = scope.mkDeployment {
            name = scope.instanceName;
            spec = {
              selector.matchLabels = scope.selectorLabels;
              template = {
                metadata.labels = scope.selectorLabels;
                spec.containers = [
                  {
                    name = "web";
                    image = "nginxinc/nginx-unprivileged:1.27-alpine";
                    securityContext.runAsNonRoot = true;
                    ports = [ (kix.port "http" 8080) ];
                    resources = {
                      requests = {
                        cpu = "10m";
                        memory = "16Mi";
                      };
                      limits.memory = "64Mi";
                    };
                  }
                ];
              };
            };
          };
          svc =
            self.deployment |> kix.service.fromWorkload { name = scope.instanceName; } |> scope.mkResource;
        }
      )
      (kix.kixlib.healthCheck {
        runtime = kix.kixlib.healthCheck.runtimes.${runtime};
        env =
          { self, ... }:
          {
            APP_URL = self.svc.out.url { };
          };
        inherit script;
      })
    ];
  };
in

kix.buildCluster {
  name = "library-images";
  modules = [
    kix.flavors.kind
    {
      instances.cnpg-system.cnpg-operator.package = packages.cnpg-operator;

      instances.checks = {
        python.package = web "python" ''
          import os, time
          from urllib.request import urlopen

          deadline = time.time() + int(os.environ["RETRY_FOR"])
          while True:
              try:
                  with urlopen(os.environ["APP_URL"], timeout=5) as r:
                      print("ok", r.status)
                  break
              except OSError as e:
                  print(e, flush=True)
                  if time.time() >= deadline:
                      raise
                  time.sleep(5)
        '';
        curl.package = web "shell" ''
          curl --fail --silent --show-error --output /dev/null \
            --retry-connrefused --retry 30 --retry-delay 3 --retry-max-time "$RETRY_FOR" "$APP_URL"
        '';
      };
    }
  ];
}
