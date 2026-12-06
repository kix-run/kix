// Entry point of the kix.run middleware script on bunny.net. Bundle it into
// one file before `bunny scripts deploy`:
//
//   npx esbuild web/bunny/main.mjs --bundle --format=esm --platform=neutral --external:node:process --outfile=web/bunny/dist/middleware.js
//
// The pull zone's origin serves the site, so `url` matters only when the
// script runs locally.
import * as BunnySDK from '@bunny.net/edgescript-sdk';

import { onClientRequest, onClientResponse } from './middleware.mjs';

BunnySDK.net.http
  .servePullZone({ url: 'https://kix.run' })
  .onClientRequest(onClientRequest)
  .onClientResponse(onClientResponse);
