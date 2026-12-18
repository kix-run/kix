# The gateway's nginx.conf: one HTTP port that sends each path of Loki's
# HTTP API to the component that serves it. default.nix holds the
# package's documentation.
#
# The routes follow the gateway of upstream's Helm chart in distributed
# mode (`loki.nginxFile` in production/helm/loki/templates/_helpers.tpl at
# v3.7.11): pushes to the distributors, the rules API to the rulers, the
# delete API to the compactor, tail with its WebSocket upgrade and the
# rest of `/loki/api/v1/` to the query frontends. Where this differs from
# the chart:
#   - `/ring` and `/memberlist` go to the distributors, which serve the
#     same ingester ring and gossip pages, where the chart sends them to an
#     ingester. The gateway then needs no route to the ingesters.
#   - Left out: the per-pod pages (`/flush`, `/ingester/`, `/config`, and
#     the index gateway's and scheduler's ring pages), since a gateway
#     reaches one pod of each component at random; and `/ui`, Loki's
#     experimental web UI.
#
# Each backend is an `upstream` group, so nginx resolves its Service name
# once at start and needs no resolver. The Services are ClusterIP, so the
# address stays valid while the Service exists.
{ lib }:
{
  # The port the gateway listens on.
  port,
  # "host:port" of each component's HTTP Service. `ruler` is null when no
  # ruler runs.
  distributor,
  queryFrontend,
  compactor,
  ruler,
}:
let
  route = match: backend: ''
    location ${match} {
      proxy_pass http://${backend};
    }
  '';
  # A push body goes straight to the distributor, rather than into a file
  # under /tmp first.
  pushRoute = path: ''
    location = ${path} {
      proxy_request_buffering off;
      proxy_pass http://distributor;
    }
  '';
  # Tail is a WebSocket. nginx passes the upgrade only when told to.
  tailRoute = path: ''
    location = ${path} {
      proxy_set_header Upgrade $http_upgrade;
      proxy_set_header Connection "upgrade";
      proxy_pass http://query-frontend;
    }
  '';
  rulerRoutes = lib.optionalString (ruler != null) (
    lib.concatStrings [
      (route "= /ruler/ring" "ruler")
      (route "= /api/prom/rules" "ruler")
      (route "^~ /api/prom/rules/" "ruler")
      (route "= /loki/api/v1/rules" "ruler")
      (route "^~ /loki/api/v1/rules/" "ruler")
      (route "= /prometheus/api/v1/alerts" "ruler")
      (route "= /prometheus/api/v1/rules" "ruler")
    ]
  );
in
''
  # Two workers; each tail holds two connections for as long as it runs.
  worker_processes 2;
  error_log /dev/stderr;
  pid /tmp/nginx.pid;

  events {
    worker_connections 4096;
  }

  http {
    client_body_temp_path /tmp/client_temp;
    proxy_temp_path /tmp/proxy_temp;
    fastcgi_temp_path /tmp/fastcgi_temp;
    uwsgi_temp_path /tmp/uwsgi_temp;
    scgi_temp_path /tmp/scgi_temp;

    # Loki's distributor takes pushes of up to 100 MiB
    # (`distributor.max_recv_msg_size`).
    client_max_body_size 100m;
    # A tail and a long query keep the connection open.
    proxy_read_timeout 600;
    proxy_send_timeout 600;
    proxy_http_version 1.1;
    # A large query answer streams to the client from memory buffers, and
    # is never spooled to /tmp, an emptyDir of 256Mi.
    proxy_max_temp_file_size 0;

    default_type application/octet-stream;
    log_format main '$remote_addr [$time_local] $status "$request" $body_bytes_sent $request_time';
    # Only failed requests are logged.
    map $status $loggable {
      ~^[23] 0;
      default 1;
    }
    access_log /dev/stderr main if=$loggable;

    upstream distributor {
      server ${distributor};
    }
    upstream query-frontend {
      server ${queryFrontend};
    }
    upstream compactor {
      server ${compactor};
    }
  ${lib.optionalString (ruler != null) ''
    upstream ruler {
      server ${ruler};
    }
  ''}
    server {
      listen ${toString port};

      # The gateway's own probes.
      location = / {
        return 200 'OK';
      }

      ${pushRoute "/api/prom/push"}
      ${pushRoute "/loki/api/v1/push"}
      ${pushRoute "/otlp/v1/logs"}
      ${route "= /distributor/ring" "distributor"}
      ${route "= /ring" "distributor"}
      ${route "= /memberlist" "distributor"}

      ${rulerRoutes}

      ${route "= /compactor/ring" "compactor"}
      ${route "= /loki/api/v1/delete" "compactor"}
      ${route "= /loki/api/v1/cache/generation_numbers" "compactor"}

      ${route "= /ready" "query-frontend"}
      ${tailRoute "/api/prom/tail"}
      ${tailRoute "/loki/api/v1/tail"}
      ${route "^~ /api/prom/" "query-frontend"}
      ${route "^~ /loki/api/v1/" "query-frontend"}
    }
  }
''
