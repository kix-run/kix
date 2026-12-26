+++
kind = "fixed"
+++
Instances with the same name in different namespaces can now call the same Service when `networkPolicy.enable = true`. Previously, Kix gave their generated ingress network policies the same name in the Service's namespace, stopping the build with a `Duplicate resource` error. When an instance calls a Service in another namespace, Kix now prefixes the generated ingress policy's name with the calling instance's namespace (for example, `apps-client-deployment-client-to-backend-ingress`).
